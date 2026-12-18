//! `specrail mv`: moves and retitles sections, and moves spec files and
//! directories, rewriting every reference and dependency entry to match.
//! mv never overwrites a file or a section; `specrail swap` exchanges two.

const builtin = @import("builtin");
const std = @import("std");

const cli = @import("../cli.zig");
const edit = @import("edit.zig");
const files = @import("../files.zig");
const refs = @import("../spec/refs.zig");

const Editor = edit.Editor;
const Error = edit.Error;
const Outline = edit.Outline;

/// Help text for `specrail mv --help`.
pub const usage =
    \\Usage: specrail mv <from> <to>
    \\       specrail mv <section> --before <section>
    \\       specrail mv <section> --after <section>
    \\
    \\Move or retitle a section, or move a spec file or a directory of specs,
    \\and rewrite every reference, citation and dependency entry that names what
    \\moved.
    \\Sections are given in reference form, each quoted as one argument:
    \\
    \\  specrail mv 'specs/a.spec.md § 1.2 Old title' 'specs/a.spec.md § 1.2 New title'
    \\  specrail mv 'specs/a.spec.md § 1.2 Title' 'specs/b.spec.md § 4 Title'
    \\  specrail mv 'specs/a.spec.md § 1.2 Title' --before 'specs/a.spec.md § 1.1 Other'
    \\  specrail mv specs/auth/login.spec.md specs/identity/login.spec.md
    \\
    \\mv never overwrites a file or a section. A destination number must be the
    \\next free number under its parent, counted before the move. To put a
    \\section among others, use --before or --after; to exchange two sections,
    \\use specrail swap.
    \\
    \\A moved section keeps its status: where its new place would give it another,
    \\mv writes the one it had into its metadata block.
    \\
    \\Paths are relative to the project root. A spec file moves together with the
    \\directory it is the parent file of, and a directory with its parent file.
    \\mv prints the new address of a section it moved, then each file it changed.
    \\
    \\A moved section also keeps its cells, writing the platforms and the status
    \\for each platform it had where its new place would change them. A move that
    \\would lose cells, because its new place's scope lacks their platforms,
    \\changes nothing unless --drop-platforms is given.
    \\
    \\Options:
    \\  --before <section>   Put the section directly before <section>
    \\  --after <section>    Put the section directly after <section> and its subsections
    \\  --drop-platforms     Move it even if it loses cells, and take out the keys that name them
    \\  --help               Show this help
    \\
;

const spec_suffix = ".spec.md";

/// Where `--before` and `--after` put a section, relative to another.
const Placement = enum { after, before };

/// What `specrail mv` was asked to do.
const Request = struct {
    from: []const u8,
    /// The destination, or the section given to `--before` or `--after`.
    target: []const u8,
    placement: ?Placement = null,
    drop_platforms: bool = false,
};

fn placementOf(option: []const u8) ?Placement {
    if (std.mem.eql(u8, option, "--before")) return .before;
    if (std.mem.eql(u8, option, "--after")) return .after;
    return null;
}

/// Reads the arguments; null once a usage error has been reported.
fn parse(ctx: *cli.Ctx, args: []const []const u8) cli.Error!?Request {
    var positional: std.ArrayList([]const u8) = .empty;
    defer positional.deinit(ctx.arena);
    var placement: ?Placement = null;
    var anchor: []const u8 = "";
    var drop_platforms = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (!std.mem.startsWith(u8, a, "--")) {
            try positional.append(ctx.arena, a);
            continue;
        }
        if (std.mem.eql(u8, a, "--drop-platforms")) {
            drop_platforms = true;
            continue;
        }
        const eq = std.mem.findScalar(u8, a, '=');
        const p = placementOf(a[0 .. eq orelse a.len]) orelse {
            _ = try cli.usageError(ctx, "mv", "unknown option '{s}'", .{a});
            return null;
        };
        if (placement != null) {
            _ = try cli.usageError(ctx, "mv", "give only one of --before and --after", .{});
            return null;
        }
        placement = p;
        if (eq) |at| {
            anchor = a[at + 1 ..];
        } else if (i + 1 < args.len) {
            i += 1;
            anchor = args[i];
        } else {
            _ = try cli.usageError(ctx, "mv", "{s} takes a section", .{a});
            return null;
        }
    }
    const wanted: usize = if (placement == null) 2 else 1;
    if (positional.items.len != wanted) {
        const msg = "mv takes what to move, and where: a destination, or --before or --after";
        _ = try cli.usageError(ctx, "mv", msg, .{});
        return null;
    }
    const to = if (placement == null) positional.items[1] else anchor;
    return .{
        .from = positional.items[0],
        .target = to,
        .placement = placement,
        .drop_platforms = drop_platforms,
    };
}

/// Plans the move a request names.
fn plan(e: *Editor, r: Request) Error!void {
    const from_text = std.mem.trim(u8, r.from, " \t");
    const to_text = std.mem.trim(u8, r.target, " \t");
    const section_move = edit.isSection(from_text);
    if (section_move != edit.isSection(to_text)) {
        return e.misuse("a section moves to a section, and a path to a path", .{});
    }
    if (!section_move) {
        if (r.placement != null) return e.misuse("--before and --after move sections", .{});
        return movePath(e, from_text, to_text);
    }
    const from = try e.section(from_text);
    const to = try e.section(to_text);
    const placement = r.placement orelse return moveSection(e, from, to);
    return placeSection(e, from, to, placement);
}

/// Plans the move of a spec file or a directory of specs, and of the
/// directory or parent file that goes with it, and the rewriting of every
/// reference and dependency entry that names a moved spec file.
fn movePath(e: *Editor, old_arg: []const u8, new_arg: []const u8) Error!void {
    const old = try e.specPath(old_arg);
    const new = try e.specPath(new_arg);
    try outsideNested(e, new);
    const file = std.mem.endsWith(u8, old, spec_suffix);
    if (file != std.mem.endsWith(u8, new, spec_suffix)) {
        const msg = "a spec file moves to a spec file path, and a directory to a directory";
        return e.misuse(msg, .{});
    }
    if (file) {
        try planFile(e, old, new);
    } else {
        try planDirectory(e, old, new);
    }
    for (e.pending.moves.items) |mv| {
        if (try e.pending.exists(mv.new)) {
            return e.stop(2, "{s} already exists; nothing was moved", .{mv.new});
        }
    }
    var paths: edit.Paths = .{};
    for (e.proj.spec_files) |f| {
        const now = try e.pending.finalPath(f.path);
        if (now.ptr != f.path.ptr) try paths.moved.put(e.ctx.arena, f.path, now);
    }
    try e.rewriteAll(paths.rewriter(), &.{});
}

/// Plans the move of a spec file, and of the directory it is the parent file
/// of when there is one.
fn planFile(e: *Editor, old: []const u8, new: []const u8) Error!void {
    const arena = e.ctx.arena;
    if (e.by_path.get(old) == null) return e.stop(2, "there is no spec file {s}", .{old});
    try e.pending.moves.append(arena, .{ .old = old, .new = new });
    // The root file's directory is the spec root itself, which never moves.
    const root = e.proj.config.spec_root;
    const slash = if (root.len == 0) "" else "/";
    const root_file = try std.mem.concat(arena, u8, &.{ root, slash, "root.spec.md" });
    if (std.mem.eql(u8, old, root_file)) return;
    const old_dir = old[0 .. old.len - spec_suffix.len];
    if (!try e.pending.isDirectory(old_dir)) return;
    if (files.isUnder(new, old_dir)) {
        return e.misuse("{s} cannot move into {s}, which moves with it", .{ old, old_dir });
    }
    const new_dir = new[0 .. new.len - spec_suffix.len];
    try e.pending.moves.append(arena, .{ .old = old_dir, .new = new_dir });
}

/// Plans the move of a directory, and of its parent file when there is one.
fn planDirectory(e: *Editor, old: []const u8, new: []const u8) Error!void {
    const arena = e.ctx.arena;
    if (!try e.pending.isDirectory(old)) return e.stop(2, "there is no directory {s}", .{old});
    if (files.isUnder(new, old)) return e.misuse("{s} cannot move into itself", .{old});
    try e.pending.moves.append(arena, .{ .old = old, .new = new });
    const old_file = try std.mem.concat(arena, u8, &.{ old, spec_suffix });
    if (e.by_path.get(old_file) == null) return;
    const new_file = try std.mem.concat(arena, u8, &.{ new, spec_suffix });
    try e.pending.moves.append(arena, .{ .old = old_file, .new = new_file });
}

/// Stops the command when `path`, a destination, lies in a nested project,
/// whose files the project does not read.
fn outsideNested(e: *Editor, path: []const u8) Error!void {
    const root = files.nestedProject(path, e.proj.nested) orelse return;
    const msg = "'{s}' lies in {s}, a nested project with a specrail.toml of its own, " ++
        "whose files this project does not read";
    return e.misuse(msg, .{ path, root });
}

/// Checks the spec file a section moves to, and returns its index; null for
/// a spec file mv creates.
fn destination(e: *Editor, to: refs.Form) Error!?usize {
    if (e.by_path.get(to.path)) |d| {
        if (!e.rewritable(d)) return e.refuse(d);
        return d;
    }
    try outsideNested(e, to.path);
    if (!std.mem.endsWith(u8, to.path, spec_suffix)) {
        return e.misuse("{s} is not a spec file path", .{to.path});
    }
    if (try e.pending.exists(to.path)) {
        return e.stop(2, "{s} exists but is not a spec file mv can write", .{to.path});
    }
    return null;
}

/// The number after the last child of the section numbered `parent`, or of
/// the top level when `parent` is empty, which has `children` children.
fn nextNumber(e: *Editor, parent: []const u8, children: usize) Error![]const u8 {
    if (parent.len == 0) return e.ctx.arena.print("{d}", .{children + 1});
    return e.ctx.arena.print("{s}.{d}", .{ parent, children + 1 });
}

/// Where a section numbered `to.number` goes in `o` as it is now: after the
/// last section under its parent. Stops mv when the parent does not exist,
/// when a section has the number already, or when the number skips one.
fn freeSlot(e: *Editor, o: *const Outline, to: refs.Form) Error!usize {
    const number = to.number;
    const dot = std.mem.findScalarLast(u8, number, '.');
    const parent = if (dot) |d| number[0..d] else "";
    var start: usize = 0;
    var end = o.entries.items.len;
    var child_level: u8 = 1;
    if (dot != null) {
        const numbers = try o.positions(e.ctx.arena);
        const index = for (numbers, 0..) |n, i| {
            if (std.mem.eql(u8, n, parent)) break i;
        } else {
            const msg = "§ {s} cannot go in {s}: it has no § {s}";
            return e.stop(2, msg, .{ number, o.path, parent });
        };
        start = index + 1;
        end = o.subtreeEnd(index);
        child_level = o.entries.items[index].level + 1;
    }
    var children: usize = 0;
    for (o.entries.items[start..end]) |x| {
        if (x.level == child_level) children += 1;
    }
    const next = try nextNumber(e, parent, children);
    const last = number[if (dot) |d| d + 1 else 0..];
    const k = std.fmt.parseInt(usize, last, 10) catch 0;
    if (k == 0 or k > children + 1) {
        const msg = "§ {s} cannot go in {s}: the next free number there is § {s}";
        return e.stop(2, msg, .{ number, o.path, next });
    }
    if (k <= children) {
        const msg = "§ {s} already exists in {s}, and mv does not overwrite sections. " ++
            "The next free number there is § {s}; to put a section among others, use " ++
            "--before or --after, and to exchange two, use specrail swap";
        return e.stop(2, msg, .{ number, o.path, next });
    }
    return end;
}

/// Moves or retitles a section, with its subtree, to a destination number no
/// other section has.
fn moveSection(e: *Editor, from: refs.Form, to: refs.Form) Error!void {
    const source = try e.find(from, "source");
    const same_file = std.mem.eql(u8, from.path, to.path);
    if (same_file and std.mem.eql(u8, from.number, to.number)) {
        return retitle(e, source, to.title);
    }
    var src = try e.outline(source.file);
    // The destination number counts sections by position, so it is compared
    // with the number the source's position gives it, not the one written.
    const source_number = (try src.positions(e.ctx.arena))[source.index];
    if (same_file and edit.isBelow(to.number, source_number)) {
        return e.stop(2, "§ {s} lies inside the subtree being moved", .{to.number});
    }
    const di = try destination(e, to);
    var other: ?Outline = if (same_file)
        null
    else if (di) |d|
        try e.outline(d)
    else
        Outline.empty(to.path, src.newline);
    const dst = if (other) |*o| o else &src;
    const at = try freeSlot(e, dst, to);
    const block = try src.take(e.ctx.arena, source.index);
    try e.relevel(block, refs.depth(to.number), .first);
    block[0].title = to.title;
    // The destination was counted before the section was taken out.
    const index = if (same_file and at > source.index) at - block.len else at;
    return land(e, &src, if (other) |*o| o else null, block, index);
}

/// Moves a section, with its subtree and its title, directly before or after
/// another section, at that section's heading level.
fn placeSection(e: *Editor, from: refs.Form, near: refs.Form, placement: Placement) Error!void {
    const source = try e.find(from, "source");
    const role = switch (placement) {
        .after => "--after section",
        .before => "--before section",
    };
    const target = try e.find(near, role);
    const same_file = source.file == target.file;
    const itself = target.index == source.index or e.contains(source, target);
    if (same_file and itself) {
        return e.stop(2, "§ {s} cannot go next to itself or a section inside it", .{from.number});
    }
    var src = try e.outline(source.file);
    var other: ?Outline = if (same_file) null else try e.outline(target.file);
    const dst = if (other) |*o| o else &src;
    const level = dst.entries.items[target.index].level;
    const at = switch (placement) {
        .after => dst.subtreeEnd(target.index),
        .before => target.index,
    };
    const block = try src.take(e.ctx.arena, source.index);
    try e.relevel(block, level, .first);
    const index = if (same_file and at > source.index) at - block.len else at;
    return land(e, &src, if (other) |*o| o else null, block, index);
}

/// Inserts a moving block at `index` in the destination outline, which is
/// `other`, or `src` when that is null, and finishes the move.
fn land(
    e: *Editor,
    src: *Outline,
    other: ?*Outline,
    block: []edit.Entry,
    index: usize,
) Error!void {
    const dst = other orelse src;
    if (other) |o| try e.rebaseLinks(block, .{ .destination = o.path, .source = src.path });
    try dst.entries.insertSlice(e.ctx.arena, index, block);
    const moved = [_]edit.Name{block[0].old};
    if (other) |o| return e.finishSections(&.{ src, o }, &moved, .by_position);
    return e.finishSections(&.{src}, &moved, .by_position);
}

/// Changes a section's title in place.
fn retitle(e: *Editor, source: edit.Place, title: []const u8) Error!void {
    const file = &e.specs[source.file];
    const number = file.sections[source.index].number;
    if (file.titleTaken(source.index, number, title)) {
        const msg = "§ {s} {s} already exists in {s}, and mv does not overwrite sections";
        return e.stop(2, msg, .{ number, title, file.path });
    }
    var o = try e.outline(source.file);
    const entry = &o.entries.items[source.index];
    const moved = [_]edit.Name{entry.old};
    entry.title = title;
    // A retitle changes one heading; renumbering the file is fmt's to do.
    return e.finishSections(&.{&o}, &moved, .as_written);
}

/// Plans `specrail mv <from> <to>` on an editor already open, writing
/// nothing. The language server's rename is checked against it.
pub fn planMove(e: *Editor, from: []const u8, to: []const u8) Error!void {
    return plan(e, .{ .from = from, .target = to });
}

/// Runs `specrail mv` and returns its exit status.
pub fn run(ctx: *cli.Ctx, args: []const []const u8) cli.Error!u8 {
    const request = (try parse(ctx, args)) orelse return 2;
    var e = (try Editor.open(ctx, "mv")) orelse return 2;
    e.drop_platforms = request.drop_platforms;
    return e.conclude(plan(&e, request));
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const project = @import("../project.zig");
const sandbox = @import("../testing/sandbox.zig");

const fixture = edit.fixture;
const login = fixture.login;
const login_path = fixture.login_path;
const authProject = fixture.authProject;
const expectChecks = fixture.expectChecks;
const expectUnchanged = fixture.expectUnchanged;

/// Runs `specrail mv` with `args` in the sandbox.
fn runMv(s: *sandbox.Sandbox, args: []const []const u8) !sandbox.Sandbox.Output {
    var argv: [5][]const u8 = .{ "mv", "", "", "", "" };
    for (args, 1..) |a, i| argv[i] = a;
    return s.runAtRoot(argv[0 .. args.len + 1]);
}

// specrail: verifies specs/cli/mv.spec.md § 1.1 Move a spec file
test "a spec file moves with the directory it is the parent of" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    // specs/auth.spec.md is the parent file of specs/auth/, whose
    // login.spec.md a dependency entry and references name.
    try authProject(&s);
    try testing.expect(s.exists("specs/auth/login.spec.md"));
    const o = try runMv(&s, &.{ "specs/auth.spec.md", "specs/identity.spec.md" });
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expect(!s.exists("specs/auth.spec.md"));
    try testing.expect(!s.exists("specs/auth"));
    try testing.expectEqualStrings("Auth context.\n", try s.read("specs/identity.spec.md"));
    try testing.expectEqualStrings(login, try s.read("specs/identity/login.spec.md"));
    const dependency = "\"specs/identity/login.spec.md § 1.2 Google\"";
    try sandbox.expectContains(try s.read("specs/other.spec.md"), dependency);
    try testing.expectEqualStrings(
        \\// specrail: verifies specs/identity/login.spec.md § 1.1 Password
        \\// specrail: verifies specs/identity/login.spec.md § 1.2 Google
        \\// specrail: verifies specs/identity/login.spec.md § 2 Logout
        \\// specrail: verifies specs/other.spec.md § 1 Waits
        \\
    , try s.read("src/t.zig"));
    try expectChecks(&s);
}

// specrail: verifies specs/cli/mv.spec.md § 4.2 Report
test "after moving a spec file, mv prints the new path of each file it moved or wrote" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const o = try runMv(&s, &.{ "specs/auth.spec.md", "specs/identity.spec.md" });
    try testing.expectEqual(@as(u8, 0), o.code);
    // The parent file and the file in its directory moved, and the files of
    // the dependency entry and the references naming it were written: one
    // path a line.
    try testing.expectEqualStrings(
        \\specs/identity.spec.md
        \\specs/identity/login.spec.md
        \\specs/other.spec.md
        \\src/t.zig
        \\
    , o.stdout);
    try testing.expectEqualStrings("", o.stderr);
}

// specrail: verifies specs/cli/mv.spec.md § 1.2 Move a directory
test "a directory moves with its parent file, and with every file in it" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    // specs/auth/ holds login.spec.md, which a dependency entry and
    // references name, and specs/auth.spec.md is its parent file.
    try authProject(&s);
    // Files under the spec root other than spec files move with their
    // directory, and specrail does not read them, even those git ignores.
    try s.write("specs/auth/notes.txt", "Notes.\n");
    try s.write("specs/auth/drafts/old.log", "Old.\n");
    try s.write(".gitignore", "*.log\n");
    const o = try runMv(&s, &.{ "specs/auth/", "./specs/identity" });
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expect(!s.exists("specs/auth"));
    try testing.expect(!s.exists("specs/auth.spec.md"));
    try testing.expectEqualStrings("Auth context.\n", try s.read("specs/identity.spec.md"));
    try testing.expectEqualStrings(login, try s.read("specs/identity/login.spec.md"));
    try testing.expectEqualStrings("Notes.\n", try s.read("specs/identity/notes.txt"));
    try testing.expectEqualStrings("Old.\n", try s.read("specs/identity/drafts/old.log"));
    const dependency = "\"specs/identity/login.spec.md § 1.2 Google\"";
    try sandbox.expectContains(try s.read("specs/other.spec.md"), dependency);
    try testing.expectEqualStrings(
        \\// specrail: verifies specs/identity/login.spec.md § 1.1 Password
        \\// specrail: verifies specs/identity/login.spec.md § 1.2 Google
        \\// specrail: verifies specs/identity/login.spec.md § 2 Logout
        \\// specrail: verifies specs/other.spec.md § 1 Waits
        \\
    , try s.read("src/t.zig"));
    try expectChecks(&s);
}

// specrail: verifies specs/cli/mv.spec.md § 1.2 Move a directory
test "files that name each other move with their directory, and name each other where they went" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    // Each of these changes, so its new content is written in specs/auth/
    // before specs/auth/ moves, and has to be found again after.
    try s.write("specs/auth/a.spec.md",
        \\# § 1 Login
        \\```toml
        \\dependencies = ["specs/auth/deep/b.spec.md § 1 Session"]
        \\```
        \\It MUST log in.
        \\
    );
    try s.write("specs/auth/deep/b.spec.md",
        \\# § 1 Session
        \\
        \\It MUST last, as [specs/auth/a.spec.md § 1 Login](../a.spec.md#-1-login) says.
        \\
    );
    try s.write("src/t.zig",
        \\// specrail: verifies specs/auth/a.spec.md § 1 Login
        \\// specrail: verifies specs/auth/deep/b.spec.md § 1 Session
        \\
    );
    const o = try runMv(&s, &.{ "specs/auth", "specs/identity" });
    try testing.expectEqualStrings("", o.stderr);
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expect(!s.exists("specs/auth"));
    try testing.expectEqualStrings(
        \\# § 1 Login
        \\```toml
        \\dependencies = ["specs/identity/deep/b.spec.md § 1 Session"]
        \\```
        \\It MUST log in.
        \\
    , try s.read("specs/identity/a.spec.md"));
    try testing.expectEqualStrings(
        \\# § 1 Session
        \\
        \\It MUST last, as [specs/identity/a.spec.md § 1 Login](../a.spec.md#-1-login) says.
        \\
    , try s.read("specs/identity/deep/b.spec.md"));
    try testing.expectEqualStrings(
        \\// specrail: verifies specs/identity/a.spec.md § 1 Login
        \\// specrail: verifies specs/identity/deep/b.spec.md § 1 Session
        \\
    , try s.read("src/t.zig"));
    // No temporary file is left behind.
    try testing.expect(!s.exists("specs/identity/.a.spec.md.0.specrail-tmp"));
    try testing.expect(!s.exists("specs/identity/deep/.b.spec.md.1.specrail-tmp"));
}

// specrail: verifies specs/cli/mv.spec.md § 4.2 Report
test "after moving a directory, mv reports every file that moved with it, read or not" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    // Neither of these is a file specrail reads, and git ignores the log.
    try s.write("specs/auth/notes.txt", "Notes.\n");
    try s.write("specs/auth/drafts/old.log", "Old.\n");
    try s.write(".gitignore", "*.log\n");
    const o = try runMv(&s, &.{ "specs/auth/", "./specs/identity" });
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings(
        \\specs/identity.spec.md
        \\specs/identity/drafts/old.log
        \\specs/identity/login.spec.md
        \\specs/identity/notes.txt
        \\specs/other.spec.md
        \\src/t.zig
        \\
    , o.stdout);
    try testing.expectEqualStrings("", o.stderr);
}

// specrail: verifies specs/cli/mv.spec.md § 4.2 Report
test "a directory whose files cannot be listed is not moved" {
    // On Windows, permission bits cannot make a directory unlistable.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    try s.write("specs/auth/private/key.txt", "Key.\n");
    const dir = s.tmp.dir;
    try dir.setFilePermissions(testing.io, "specs/auth/private", .fromMode(0o000), .{});
    // Wherever the directory ends up, it must be readable again to be removed.
    const readable: std.Io.File.Permissions = .fromMode(0o755);
    defer dir.setFilePermissions(testing.io, "specs/auth/private", readable, .{}) catch {};
    defer dir.setFilePermissions(testing.io, "specs/identity/private", readable, .{}) catch {};
    // A user who can read it anyway, such as root, cannot run this test.
    const opened = dir.openDir(testing.io, "specs/auth/private", .{ .iterate = true });
    const listable = if (opened) |d| yes: {
        d.close(testing.io);
        break :yes true;
    } else |_| false;
    if (listable) return error.SkipZigTest;
    const o = try runMv(&s, &.{ "specs/auth", "specs/identity" });
    try testing.expectEqual(@as(u8, 2), o.code);
    try testing.expectEqualStrings("", o.stdout);
    try sandbox.expectContains(o.stderr, "cannot list the files in specs/auth");
    try expectUnchanged(&s);
}

// specrail: verifies specs/cli/mv.spec.md § 1.3 Existing destination
test "mv changes nothing when a destination path exists" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    try s.write("specs/identity/notes.md", "In the way.\n");
    const with_dir = try runMv(&s, &.{ "specs/auth.spec.md", "specs/identity.spec.md" });
    try testing.expectEqual(@as(u8, 2), with_dir.code);
    try testing.expectEqualStrings("", with_dir.stdout);
    try sandbox.expectContains(with_dir.stderr, "specs/identity already exists");
    const file = try runMv(&s, &.{ "specs/auth.spec.md", "specs/other.spec.md" });
    try testing.expectEqual(@as(u8, 2), file.code);
    try testing.expect(s.exists("specs/auth.spec.md"));
    try testing.expect(s.exists("specs/auth/login.spec.md"));
    try testing.expectEqualStrings("In the way.\n", try s.read("specs/identity/notes.md"));
}

// specrail: verifies specs/cli/mv.spec.md § 1.4 Root file
test "the root file moves alone, never with the spec root" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    // The root file is no directory's parent file, not even one named root.
    try s.write("specs/root/notes.md", "Notes.\n");
    const o = try runMv(&s, &.{ "specs/root.spec.md", "specs/overview.spec.md" });
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings("specs/overview.spec.md\n", o.stdout);
    try testing.expectEqualStrings("Root context.\n", try s.read("specs/overview.spec.md"));
    try testing.expect(s.exists(login_path));
    try testing.expect(s.exists("specs/root/notes.md"));
}

// specrail: verifies specs/cli.spec.md § 1.5 Paths on Windows
test "on Windows, mv takes paths written with backslashes, and writes them with slashes" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const to = "specs\\identity\\login.spec.md";
    const file = [_][]const u8{ "mv", "specs\\auth\\login.spec.md", to };
    const moved = try s.runIn("", &file, .{ .backslash_paths = true });
    try testing.expectEqual(@as(u8, 0), moved.code);
    try sandbox.expectContains(moved.stdout, "specs/identity/login.spec.md\n");
    try testing.expect(s.exists("specs/identity/login.spec.md"));
    const password = "// specrail: verifies specs/identity/login.spec.md § 1.1 Password\n";
    try sandbox.expectContains(try s.read("src/t.zig"), password);
    const from = "specs\\identity\\login.spec.md § 2 Logout";
    const section = [_][]const u8{ "mv", from, "specs\\identity\\logout.spec.md § 1 Logout" };
    const retitled = try s.runIn("", &section, .{ .backslash_paths = true });
    try testing.expectEqual(@as(u8, 0), retitled.code);
    const logout = "// specrail: verifies specs/identity/logout.spec.md § 1 Logout\n";
    try sandbox.expectContains(try s.read("src/t.zig"), logout);
}

// specrail: verifies specs/cli/mv.spec.md § 2.1 Source must match
test "a stale or dangling source, or section to go next to, changes nothing" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const stale = try runMv(&s, &.{ login_path ++ " § 1.2 Gogle", login_path ++ " § 3 X" });
    try testing.expectEqual(@as(u8, 1), stale.code);
    try testing.expectEqualStrings("", stale.stdout);
    try sandbox.expectContains(stale.stderr, "stale source § 1.2 Gogle");
    const dangling = try runMv(&s, &.{ login_path ++ " § 9 Nope", login_path ++ " § 3 X" });
    try testing.expectEqual(@as(u8, 1), dangling.code);
    try sandbox.expectContains(dangling.stderr, "dangling source");
    // § 1.1 Password is under another parent than § 2.1, so not the one it meant.
    const elsewhere = try runMv(&s, &.{ login_path ++ " § 2.1 Password", login_path ++ " § 3 X" });
    try testing.expectEqual(@as(u8, 1), elsewhere.code);
    try sandbox.expectContains(elsewhere.stderr, "dangling source: " ++ login_path ++
        " has no § 2.1 and no section titled 'Password' under § 2");
    const logout = login_path ++ " § 2 Logout";
    const near = try runMv(&s, &.{ logout, "--after", login_path ++ " § 1.3 Nope" });
    try testing.expectEqual(@as(u8, 1), near.code);
    try sandbox.expectContains(near.stderr, "dangling --after section");
    try expectUnchanged(&s);
}

// specrail: verifies specs/cli/mv.spec.md § 4.2 Report
test "mv prints its errors to stderr, and nothing to stdout" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const stale = try runMv(&s, &.{ login_path ++ " § 1.2 Gogle", login_path ++ " § 3 X" });
    try testing.expectEqual(@as(u8, 1), stale.code);
    try testing.expectEqualStrings("", stale.stdout);
    try sandbox.expectContains(stale.stderr, "specrail: stale source § 1.2 Gogle");
    // § 1 is Login's, so Logout cannot take it.
    const taken = try runMv(&s, &.{ login_path ++ " § 2 Logout", login_path ++ " § 1 Logout" });
    try testing.expectEqual(@as(u8, 2), taken.code);
    try testing.expectEqualStrings("", taken.stdout);
    try sandbox.expectContains(taken.stderr, "specrail: § 1 already exists in " ++ login_path);
    try expectUnchanged(&s);
}

// specrail: verifies specs/cli/mv.spec.md § 2.2 Retitle
test "a retitled section takes its references and dependency entries along" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const new_name = login_path ++ " § 1.2 Google sign-in";
    const o = try runMv(&s, &.{ login_path ++ " § 1.2 Google", new_name });
    try testing.expectEqual(@as(u8, 0), o.code);
    // The heading's title changes, and nothing else in the file.
    const old = "## § 1.2 Google\n";
    const new = "## § 1.2 Google sign-in\n";
    const renamed = try std.mem.replaceOwned(u8, testing.allocator, login, old, new);
    defer testing.allocator.free(renamed);
    try testing.expectEqualStrings(renamed, try s.read(login_path));
    const dependency = "\"specs/auth/login.spec.md § 1.2 Google sign-in\"";
    try sandbox.expectContains(try s.read("specs/other.spec.md"), dependency);
    const reference = "// specrail: verifies specs/auth/login.spec.md § 1.2 Google sign-in\n";
    try sandbox.expectContains(try s.read("src/t.zig"), reference);
    try expectChecks(&s);
}

// specrail: verifies specs/cli/mv.spec.md § 4.2 Report
test "after a retitle, mv prints the section's new address first, then each file it wrote" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const new_name = login_path ++ " § 1.2 Google sign-in";
    const o = try runMv(&s, &.{ login_path ++ " § 1.2 Google", new_name });
    try testing.expectEqual(@as(u8, 0), o.code);
    // The new address in reference form, then the file of the heading, and
    // the files of the dependency entry and the reference naming it.
    try testing.expectEqualStrings(
        \\specs/auth/login.spec.md § 1.2 Google sign-in
        \\specs/auth/login.spec.md
        \\specs/other.spec.md
        \\src/t.zig
        \\
    , o.stdout);
    try testing.expectEqualStrings("", o.stderr);
}

// specrail: verifies specs/cli/mv.spec.md § 2.2 Retitle
test "a retitle rewrites citations as it rewrites references, keeping their word" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    // Citations of § 2 Logout, in a source file and in a spec file's context.
    try s.write("src/cite.zig", "// specrail: see specs/auth/login.spec.md § 2 Logout\n");
    const notes = "Notes.\n- specrail: see specs/auth/login.spec.md § 2 Logout\n";
    try s.write("specs/notes.spec.md", notes);
    const o = try runMv(&s, &.{ login_path ++ " § 2 Logout", login_path ++ " § 2 Sign out" });
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings(
        "// specrail: see specs/auth/login.spec.md § 2 Sign out\n",
        try s.read("src/cite.zig"),
    );
    try testing.expectEqualStrings(
        "Notes.\n- specrail: see specs/auth/login.spec.md § 2 Sign out\n",
        try s.read("specs/notes.spec.md"),
    );
    const reference = "// specrail: verifies specs/auth/login.spec.md § 2 Sign out\n";
    try sandbox.expectContains(try s.read("src/t.zig"), reference);
    try expectChecks(&s);
}

// specrail: verifies specs/cli/mv.spec.md § 2.3 Move a section
test "a moved section takes its citations along, as it takes its references, keeping their word" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    // Citations of § 2 Logout, in a source file and in a spec file's context.
    try s.write("src/cite.zig", "// specrail: see specs/auth/login.spec.md § 2 Logout\n");
    const notes = "Notes.\n- specrail: see specs/auth/login.spec.md § 2 Logout\n";
    try s.write("specs/notes.spec.md", notes);
    const o = try runMv(&s, &.{ login_path ++ " § 2 Logout", "specs/session.spec.md § 1 Logout" });
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings(
        "// specrail: see specs/session.spec.md § 1 Logout\n",
        try s.read("src/cite.zig"),
    );
    try testing.expectEqualStrings(
        "Notes.\n- specrail: see specs/session.spec.md § 1 Logout\n",
        try s.read("specs/notes.spec.md"),
    );
    const reference = "// specrail: verifies specs/session.spec.md § 1 Logout\n";
    try sandbox.expectContains(try s.read("src/t.zig"), reference);
    try expectChecks(&s);
}

// specrail: verifies specs/cli.spec.md § 1.4 Sections pasted from a line
test "mv takes sections pasted from a reference or a citation, with the word" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    // Each section starts with the word of the line it was pasted from and
    // whitespace after it, a space, a tab or two spaces, which mv ignores.
    const verifies = "verifies " ++ login_path ++ " § 2 Logout";
    const see = "see\t" ++ login_path ++ " § 2 Sign out";
    const retitled = try runMv(&s, &.{ verifies, see });
    try testing.expectEqual(@as(u8, 0), retitled.code);
    try sandbox.expectContains(retitled.stdout, login_path ++ " § 2 Sign out\n");
    const sign_out = "see  " ++ login_path ++ " § 2 Sign out";
    const login_section = "verifies " ++ login_path ++ " § 1 Login";
    const moved = try runMv(&s, &.{ sign_out, "--before", login_section });
    try testing.expectEqual(@as(u8, 0), moved.code);
    try sandbox.expectContains(moved.stdout, login_path ++ " § 1 Sign out\n");
    try testing.expect(std.mem.startsWith(u8, try s.read(login_path), "# § 1 Sign out\n"));
    const reference = "// specrail: verifies specs/auth/login.spec.md § 1 Sign out\n";
    try sandbox.expectContains(try s.read("src/t.zig"), reference);
    try expectChecks(&s);
}

// specrail: verifies specs/cli/mv.spec.md § 2.2 Retitle
test "a retitle renumbers nothing, even in a file numbered out of order" {
    // Found by fuzzing the language server's rename, which kept the numbers
    // that mv's retitle renumbered by position.
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    try s.write("specs/odd.spec.md", "# § 2 One\n\nIt MUST work.\n\n# § 1 Two\n\nIt MUST work.\n");
    const o = try runMv(&s, &.{ "specs/odd.spec.md § 2 One", "specs/odd.spec.md § 2 First" });
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings("specs/odd.spec.md § 2 First\nspecs/odd.spec.md\n", o.stdout);
    const renamed = "# § 2 First\n\nIt MUST work.\n\n# § 1 Two\n\nIt MUST work.\n";
    try testing.expectEqualStrings(renamed, try s.read("specs/odd.spec.md"));
    // Found by fuzzing the rename too: a heading kept its line ending there,
    // and took the file's here.
    const mixed = "# § 1 One\n\nIt MUST work.\r\n\r\n# § 2 Two\r\n\r\nIt MUST work.\r\n";
    try s.write("specs/mixed.spec.md", mixed);
    const two = "specs/mixed.spec.md § 2 Two";
    const retitled = try runMv(&s, &.{ two, "specs/mixed.spec.md § 2 Second" });
    try testing.expectEqual(@as(u8, 0), retitled.code);
    const second = "# § 1 One\n\nIt MUST work.\r\n\r\n# § 2 Second\r\n\r\nIt MUST work.\r\n";
    try testing.expectEqualStrings(second, try s.read("specs/mixed.spec.md"));
}

// specrail: verifies specs/cli/mv.spec.md § 2.2 Retitle
test "a retitle to the number and title another section has changes nothing" {
    // Found by fuzzing: keeping the numbers, a retitle could duplicate a
    // heading that a file numbered out of order already has.
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    const twice = "# § 1 Two\n\nIt MUST work.\n\n# § 1 One\n\nIt MUST work.\n";
    try s.write("specs/twice.spec.md", twice);
    const reference = "// specrail: verifies specs/twice.spec.md § 1 Two\n";
    try s.write("src/t.zig", reference);
    const o = try runMv(&s, &.{ "specs/twice.spec.md § 1 Two", "specs/twice.spec.md § 1 One" });
    try testing.expectEqual(@as(u8, 2), o.code);
    try sandbox.expectContains(o.stderr, "§ 1 One already exists");
    try testing.expectEqualStrings("", o.stdout);
    try testing.expectEqualStrings(twice, try s.read("specs/twice.spec.md"));
    try testing.expectEqualStrings(reference, try s.read("src/t.zig"));
}

// specrail: verifies specs/cli/mv.spec.md § 2.3 Move a section
test "a section moves to another file, and what names it follows" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const o = try runMv(&s, &.{ login_path ++ " § 1 Login", "specs/other.spec.md § 2 Login" });
    try testing.expectEqual(@as(u8, 0), o.code);
    // § 1 Login leaves, so § 2 Logout becomes § 1, and Login lands after
    // § 1 Waits as § 2, its sections renumbered below it. The dependency
    // entry and the references naming any of them follow.
    try testing.expectEqualStrings("# § 1 Logout\n\nIt MUST log out.\n", try s.read(login_path));
    try testing.expectEqualStrings(
        \\# § 1 Waits
        \\```toml
        \\dependencies = ["specs/other.spec.md § 2.2 Google"]
        \\```
        \\It MUST wait.
        \\
        \\# § 2 Login
        \\
        \\## § 2.1 Password
        \\
        \\It MUST accept a password.
        \\
        \\## § 2.2 Google
        \\
        \\It MUST accept Google.
        \\
    , try s.read("specs/other.spec.md"));
    try testing.expectEqualStrings(
        \\// specrail: verifies specs/other.spec.md § 2.1 Password
        \\// specrail: verifies specs/other.spec.md § 2.2 Google
        \\// specrail: verifies specs/auth/login.spec.md § 1 Logout
        \\// specrail: verifies specs/other.spec.md § 1 Waits
        \\
    , try s.read("src/t.zig"));
    try expectChecks(&s);
}

// specrail: verifies specs/cli/mv.spec.md § 2.3 Move a section
test "a moved section takes the destination's title, after the last section under its parent" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/a.spec.md",
        \\# § 1 Logout
        \\
        \\It MUST log out.
        \\
        \\# § 2 Rest
        \\
        \\It MUST rest.
        \\
    );
    try s.write("specs/b.spec.md",
        \\# § 1 Login
        \\
        \\## § 1.1 Password
        \\
        \\It MUST accept a password.
        \\
        \\# § 2 Waits
        \\```toml
        \\dependencies = [
        \\  "specs/a.spec.md § 1 Logout",
        \\  "specs/a.spec.md § 2 Rest",
        \\]
        \\```
        \\It MUST wait.
        \\
    );
    const o = try runMv(&s, &.{ "specs/a.spec.md § 1 Logout", "specs/b.spec.md § 1.2 Sign out" });
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings("# § 1 Rest\n\nIt MUST rest.\n", try s.read("specs/a.spec.md"));
    // It goes after § 1.1, the last section under § 1, and before § 2, whose
    // entries follow it and the section its leaving renumbered.
    try testing.expectEqualStrings(
        \\# § 1 Login
        \\
        \\## § 1.1 Password
        \\
        \\It MUST accept a password.
        \\
        \\## § 1.2 Sign out
        \\
        \\It MUST log out.
        \\
        \\# § 2 Waits
        \\```toml
        \\dependencies = [
        \\  "specs/b.spec.md § 1.2 Sign out",
        \\  "specs/a.spec.md § 1 Rest",
        \\]
        \\```
        \\It MUST wait.
        \\
    , try s.read("specs/b.spec.md"));
}

// specrail: verifies specs/cli/mv.spec.md § 4.2 Report
test "after moving a section, mv prints its new address first, then each file it wrote" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const o = try runMv(&s, &.{ login_path ++ " § 1 Login", "specs/other.spec.md § 2 Login" });
    try testing.expectEqual(@as(u8, 0), o.code);
    // The new address in reference form, then the file the section left,
    // the file it went to, and the file of the references naming it.
    try testing.expectEqualStrings(
        \\specs/other.spec.md § 2 Login
        \\specs/auth/login.spec.md
        \\specs/other.spec.md
        \\src/t.zig
        \\
    , o.stdout);
    try testing.expectEqualStrings("", o.stderr);
}

// specrail: verifies specs/cli/mv.spec.md § 2.3 Move a section
test "a moved section's heading level follows its new depth" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const up = try runMv(&s, &.{ login_path ++ " § 1.1 Password", login_path ++ " § 3 Password" });
    try testing.expectEqual(@as(u8, 0), up.code);
    const down = try runMv(&s, &.{ login_path ++ " § 2 Logout", login_path ++ " § 1.2 Logout" });
    try testing.expectEqual(@as(u8, 0), down.code);
    try testing.expectEqualStrings(
        \\# § 1 Login
        \\
        \\## § 1.1 Google
        \\
        \\It MUST accept Google.
        \\
        \\## § 1.2 Logout
        \\
        \\It MUST log out.
        \\
        \\# § 2 Password
        \\
        \\It MUST accept a password.
        \\
    , try s.read(login_path));
    const reference = "// specrail: verifies specs/auth/login.spec.md § 2 Password\n";
    try sandbox.expectContains(try s.read("src/t.zig"), reference);
    try expectChecks(&s);
}

// specrail: verifies specs/cli/mv.spec.md § 2.3 Move a section
test "a section moved into a file of context alone gets a separator before it" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const o = try runMv(&s, &.{ login_path ++ " § 2 Logout", "specs/auth.spec.md § 1 Logout" });
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings(
        "Auth context.\n\n---\n\n# § 1 Logout\n\nIt MUST log out.\n",
        try s.read("specs/auth.spec.md"),
    );
    const without = login[0 .. std.mem.find(u8, login, "\n\n# § 2").? + 1];
    try testing.expectEqualStrings(without, try s.read(login_path));
    try expectChecks(&s);
}

// specrail: verifies specs/cli/mv.spec.md § 2.3 Move a section
test "a line with a carriage return inside it is context, and a blank line follows it" {
    // Found by fuzzing: mv took the line for blank and put the separator
    // right after it, where the parser, to which a carriage return inside a
    // line is content, saw no separator.
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    try s.write("specs/auth.spec.md", "Auth context.\n\t\r\t\n");
    const o = try runMv(&s, &.{ login_path ++ " § 2 Logout", "specs/auth.spec.md § 1 Logout" });
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings(
        "Auth context.\n\t\r\t\n\n---\n\n# § 1 Logout\n\nIt MUST log out.\n",
        try s.read("specs/auth.spec.md"),
    );
    try expectChecks(&s);
}

const big =
    \\# § 1 Big
    \\
    \\## § 1.1 Part
    \\
    \\### § 1.1.1 Piece
    \\
    \\#### § 1.1.1.1 Bit
    \\
    \\It MUST be a bit.
    \\
    \\#### § 1.1.1.2 Other bit
    \\
    \\It MUST be another bit.
    \\
    \\## § 1.2 Rest
    \\
    \\It MUST rest.
    \\
;

// specrail: verifies specs/cli/mv.spec.md § 2.4 Whole subtree
test "a section moves with every section below it, at any depth" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/big.spec.md", big);
    try s.write("src/t.zig",
        \\// specrail: verifies specs/big.spec.md § 1.1.1.1 Bit
        \\// specrail: verifies specs/big.spec.md § 1.1.1.2 Other bit
        \\// specrail: verifies specs/big.spec.md § 1.2 Rest
        \\
    );
    const part = "specs/big.spec.md § 1.1 Part";
    const o = try runMv(&s, &.{ part, "specs/big/part.spec.md § 1 Part" });
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings(
        \\# § 1 Part
        \\
        \\## § 1.1 Piece
        \\
        \\### § 1.1.1 Bit
        \\
        \\It MUST be a bit.
        \\
        \\### § 1.1.2 Other bit
        \\
        \\It MUST be another bit.
        \\
    , try s.read("specs/big/part.spec.md"));
    const rest = "# § 1 Big\n\n## § 1.1 Rest\n\nIt MUST rest.\n";
    try testing.expectEqualStrings(rest, try s.read("specs/big.spec.md"));
    try testing.expectEqualStrings(
        \\// specrail: verifies specs/big/part.spec.md § 1.1.1 Bit
        \\// specrail: verifies specs/big/part.spec.md § 1.1.2 Other bit
        \\// specrail: verifies specs/big.spec.md § 1.1 Rest
        \\
    , try s.read("src/t.zig"));
    try expectChecks(&s);
}

// specrail: verifies specs/cli/mv.spec.md § 2.4 Whole subtree
test "what names any section of a moved subtree, its parents included, follows it" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/big.spec.md",
        \\# § 1 Big
        \\
        \\## § 1.1 Part
        \\
        \\### § 1.1.1 Piece
        \\
        \\#### § 1.1.1.1 Bit
        \\
        \\It MUST be a bit.
        \\
        \\### § 1.1.2 Other piece
        \\
        \\It MUST be another piece.
        \\
        \\## § 1.2 Rest
        \\
        \\It MUST rest.
        \\
    );
    // A dependency entry and a citation for each section of the subtree, and
    // a reference for each leaf in it.
    try s.write("specs/waits.spec.md",
        \\# § 1 Waits
        \\```toml
        \\dependencies = [
        \\  "specs/big.spec.md § 1.1 Part",
        \\  "specs/big.spec.md § 1.1.1 Piece",
        \\  "specs/big.spec.md § 1.1.1.1 Bit",
        \\  "specs/big.spec.md § 1.1.2 Other piece",
        \\]
        \\```
        \\It MUST wait.
        \\
    );
    try s.write("src/t.zig",
        \\// specrail: see specs/big.spec.md § 1.1 Part
        \\// specrail: see specs/big.spec.md § 1.1.1 Piece
        \\// specrail: see specs/big.spec.md § 1.1.1.1 Bit
        \\// specrail: see specs/big.spec.md § 1.1.2 Other piece
        \\// specrail: verifies specs/big.spec.md § 1.1.1.1 Bit
        \\// specrail: verifies specs/big.spec.md § 1.1.2 Other piece
        \\
    );
    const o = try runMv(&s, &.{ "specs/big.spec.md § 1.1 Part", "specs/part.spec.md § 1 Part" });
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings(
        \\# § 1 Part
        \\
        \\## § 1.1 Piece
        \\
        \\### § 1.1.1 Bit
        \\
        \\It MUST be a bit.
        \\
        \\## § 1.2 Other piece
        \\
        \\It MUST be another piece.
        \\
    , try s.read("specs/part.spec.md"));
    try testing.expectEqualStrings(
        \\# § 1 Waits
        \\```toml
        \\dependencies = [
        \\  "specs/part.spec.md § 1 Part",
        \\  "specs/part.spec.md § 1.1 Piece",
        \\  "specs/part.spec.md § 1.1.1 Bit",
        \\  "specs/part.spec.md § 1.2 Other piece",
        \\]
        \\```
        \\It MUST wait.
        \\
    , try s.read("specs/waits.spec.md"));
    try testing.expectEqualStrings(
        \\// specrail: see specs/part.spec.md § 1 Part
        \\// specrail: see specs/part.spec.md § 1.1 Piece
        \\// specrail: see specs/part.spec.md § 1.1.1 Bit
        \\// specrail: see specs/part.spec.md § 1.2 Other piece
        \\// specrail: verifies specs/part.spec.md § 1.1.1 Bit
        \\// specrail: verifies specs/part.spec.md § 1.2 Other piece
        \\
    , try s.read("src/t.zig"));
}

// specrail: verifies specs/cli/mv.spec.md § 2.5 Existing destination
test "mv never overwrites a section, and points to --before, --after and swap" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const password = login_path ++ " § 1.1 Password";
    const taken = try runMv(&s, &.{ password, login_path ++ " § 1.2 Password" });
    try testing.expectEqual(@as(u8, 2), taken.code);
    try sandbox.expectContains(taken.stderr, "§ 1.2 already exists");
    try sandbox.expectContains(taken.stderr, "next free number there is § 1.3");
    try sandbox.expectContains(taken.stderr, "specrail swap");
    const logout = login_path ++ " § 2 Logout";
    const across = try runMv(&s, &.{ logout, "specs/other.spec.md § 1 Logout" });
    try testing.expectEqual(@as(u8, 2), across.code);
    try expectUnchanged(&s);
}

const four =
    \\# § 1 A
    \\
    \\## § 1.1 A1
    \\
    \\It MUST a.
    \\
    \\# § 2 B
    \\
    \\## § 2.1 B1
    \\
    \\It MUST b.
    \\
    \\# § 3 C
    \\
    \\## § 3.1 C1
    \\
    \\It MUST c.
    \\
;

// specrail: verifies specs/cli/mv.spec.md § 2.6 Valid destination
test "destinations are counted before the move, and must be the next free number" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const from = login_path ++ " § 1.1 Password";
    const orphan = try runMv(&s, &.{ from, login_path ++ " § 9.1 Password" });
    try testing.expectEqual(@as(u8, 2), orphan.code);
    const skipping = try runMv(&s, &.{ from, login_path ++ " § 4 Password" });
    try testing.expectEqual(@as(u8, 2), skipping.code);
    try sandbox.expectContains(skipping.stderr, "the next free number there is § 3");
    const top = login_path ++ " § 1 Login";
    const inside = try runMv(&s, &.{ top, login_path ++ " § 1.3 Login" });
    try testing.expectEqual(@as(u8, 2), inside.code);
    try sandbox.expectContains(inside.stderr, "inside the subtree being moved");
    try expectUnchanged(&s);
    // § 3 is C as the file reads now, so A goes under C, and becomes § 2.2
    // once it has left § 1.
    try s.write("specs/four.spec.md", four);
    const a = "specs/four.spec.md § 1 A";
    const counted = try runMv(&s, &.{ a, "specs/four.spec.md § 3.2 A" });
    try testing.expectEqual(@as(u8, 0), counted.code);
    try sandbox.expectContains(counted.stdout, "specs/four.spec.md § 2.2 A\n");
    const expected = "# § 1 B\n\n## § 1.1 B1\n\nIt MUST b.\n\n# § 2 C\n\n## § 2.1 C1\n\n" ++
        "It MUST c.\n\n## § 2.2 A\n\n### § 2.2.1 A1\n\nIt MUST a.\n";
    try testing.expectEqualStrings(expected, try s.read("specs/four.spec.md"));
}

// specrail: verifies specs/cli/mv.spec.md § 2.7 Moving to a new file
test "a section can start a new spec file at § 1" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const logout = login_path ++ " § 2 Logout";
    const refused = try runMv(&s, &.{ logout, "specs/session.spec.md § 2 Logout" });
    try testing.expectEqual(@as(u8, 2), refused.code);
    try testing.expect(!s.exists("specs/session.spec.md"));
    const o = try runMv(&s, &.{ logout, "specs/session.spec.md § 1 Logout" });
    try testing.expectEqual(@as(u8, 0), o.code);
    const created = try s.read("specs/session.spec.md");
    try testing.expectEqualStrings("# § 1 Logout\n\nIt MUST log out.\n", created);
    const reference = "// specrail: verifies specs/session.spec.md § 1 Logout\n";
    try sandbox.expectContains(try s.read("src/t.zig"), reference);
    try expectChecks(&s);
}

// specrail: verifies specs/cli/mv.spec.md § 2.8 Before and after
test "--before and --after put a section next to another, at its level" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const logout = login_path ++ " § 2 Logout";
    const before = try runMv(&s, &.{ logout, "--before", login_path ++ " § 1.1 Password" });
    try testing.expectEqual(@as(u8, 0), before.code);
    try sandbox.expectContains(before.stdout, login_path ++ " § 1.1 Logout\n");
    const after_login = "--after=" ++ login_path ++ " § 1 Login";
    const after = try runMv(&s, &.{ "specs/other.spec.md § 1 Waits", after_login });
    try testing.expectEqual(@as(u8, 0), after.code);
    try testing.expectEqualStrings(
        \\# § 1 Login
        \\
        \\## § 1.1 Logout
        \\
        \\It MUST log out.
        \\
        \\## § 1.2 Password
        \\
        \\It MUST accept a password.
        \\
        \\## § 1.3 Google
        \\
        \\It MUST accept Google.
        \\
        \\# § 2 Waits
        \\```toml
        \\dependencies = ["specs/auth/login.spec.md § 1.3 Google"]
        \\```
        \\It MUST wait.
        \\
    , try s.read(login_path));
    try testing.expectEqualStrings(
        \\// specrail: verifies specs/auth/login.spec.md § 1.2 Password
        \\// specrail: verifies specs/auth/login.spec.md § 1.3 Google
        \\// specrail: verifies specs/auth/login.spec.md § 1.1 Logout
        \\// specrail: verifies specs/auth/login.spec.md § 2 Waits
        \\
    , try s.read("src/t.zig"));
    try expectChecks(&s);
}

// specrail: verifies specs/cli/mv.spec.md § 2.8 Before and after
test "--before and --after take the whole subtree along, at its new heading level" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/a.spec.md",
        \\# § 1 One
        \\
        \\## § 1.1 Inner
        \\
        \\It MUST be inner.
        \\
        \\# § 2 Two
        \\
        \\## § 2.1 First
        \\
        \\It MUST be first.
        \\
        \\## § 2.2 Second
        \\
        \\It MUST be second.
        \\
        \\# § 3 Three
        \\
        \\It MUST be last.
        \\
    );
    const second = "specs/a.spec.md § 2.2 Second";
    const before = try runMv(&s, &.{ "specs/a.spec.md § 1 One", "--before", second });
    try testing.expectEqual(@as(u8, 0), before.code);
    // One and Inner go between First and Second, one level down.
    try testing.expectEqualStrings(
        \\# § 1 Two
        \\
        \\## § 1.1 First
        \\
        \\It MUST be first.
        \\
        \\## § 1.2 One
        \\
        \\### § 1.2.1 Inner
        \\
        \\It MUST be inner.
        \\
        \\## § 1.3 Second
        \\
        \\It MUST be second.
        \\
        \\# § 2 Three
        \\
        \\It MUST be last.
        \\
    , try s.read("specs/a.spec.md"));
    const two = "specs/a.spec.md § 1 Two";
    const after = try runMv(&s, &.{ "specs/a.spec.md § 1.2 One", "--after", two });
    try testing.expectEqual(@as(u8, 0), after.code);
    // They go after Second, the end of Two's subtree, and back up a level.
    try testing.expectEqualStrings(
        \\# § 1 Two
        \\
        \\## § 1.1 First
        \\
        \\It MUST be first.
        \\
        \\## § 1.2 Second
        \\
        \\It MUST be second.
        \\
        \\# § 2 One
        \\
        \\## § 2.1 Inner
        \\
        \\It MUST be inner.
        \\
        \\# § 3 Three
        \\
        \\It MUST be last.
        \\
    , try s.read("specs/a.spec.md"));
}

// specrail: verifies specs/cli/mv.spec.md § 2.10 Status kept
test "a moved section keeps its status, written as its own where its new place differs" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    try s.write(fixture.later_path, fixture.later);
    // A done section moved under a planned one stays done.
    const logout = login_path ++ " § 2 Logout";
    const down = try runMv(&s, &.{ logout, fixture.later_path ++ " § 1.2 Logout" });
    try testing.expectEqual(@as(u8, 0), down.code);
    // A section planned by inheritance stays planned out of it, and its
    // block gains the status in fmt's form.
    const soon = fixture.later_path ++ " § 1.1 Soon";
    const up = try runMv(&s, &.{ soon, login_path ++ " § 2 Soon" });
    try testing.expectEqual(@as(u8, 0), up.code);
    try testing.expectEqualStrings(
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
        \\# § 2 Soon
        \\```toml
        \\status  = "planned"
        \\x-owner = "a"
        \\```
        \\It MUST come soon.
        \\
    , try s.read(login_path));
    try testing.expectEqualStrings(
        \\# § 1 Later
        \\```toml
        \\status = "planned"
        \\```
        \\
        \\## § 1.1 Logout
        \\```toml
        \\status = "done"
        \\```
        \\
        \\It MUST log out.
        \\
    , try s.read(fixture.later_path));
    try expectChecks(&s);
}

// specrail: verifies specs/cli/mv.spec.md § 2.11.1 Scope kept
test "a section moved out of its scope gets the platforms it inherited, or else its scope's" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    // `clients` is ios, android and windows; `mobile` is ios and android.
    try s.write("specrail.toml", fixture.clients_toml);
    // Tray inherits clients, with Android excluded for a reason. Badge
    // inherits clients too, but the scope above leaves Windows out, and
    // nothing gives a reason for that.
    const path = "specs/a.spec.md";
    try s.write(path,
        \\# § 1 Clients
        \\```toml
        \\platforms        = ["clients"]
        \\excluded_android = "Not on Android"
        \\```
        \\## § 1.1 Tray
        \\
        \\It MUST sit in the tray.
        \\## § 1.2 Menus
        \\
        \\It MUST show menus.
        \\# § 2 Mobile
        \\```toml
        \\platforms = ["mobile"]
        \\```
        \\## § 2.1 Phones
        \\```toml
        \\platforms = ["clients"]
        \\```
        \\### § 2.1.1 Badge
        \\
        \\It MUST show a badge.
        \\# § 3 Server
        \\## § 3.1 Health
        \\
        \\It MUST report health.
        \\
    );
    // Moved to the server, which has no scope, each keeps the scope it had.
    const tray = try runMv(&s, &.{ path ++ " § 1.1 Tray", path ++ " § 3.2 Tray" });
    try testing.expectEqual(@as(u8, 0), tray.code);
    const badge = try runMv(&s, &.{ path ++ " § 2.1.1 Badge", path ++ " § 3.3 Badge" });
    try testing.expectEqual(@as(u8, 0), badge.code);
    // Tray takes the list it inherited, as written, and the exclusion that
    // list needs, with its reason.
    try sandbox.expectContains(try s.read(path),
        \\## § 3.2 Tray
        \\```toml
        \\platforms        = ["clients"]
        \\excluded_android = "Not on Android"
        \\```
        \\
        \\It MUST sit in the tray.
        \\
    );
    // `clients` would add Windows, with no reason to exclude it, so Badge
    // takes the platforms of its scope instead.
    try sandbox.expectContains(try s.read(path),
        \\## § 3.3 Badge
        \\```toml
        \\platforms = ["ios", "android"]
        \\```
        \\
        \\It MUST show a badge.
        \\
    );
}

// specrail: verifies specs/cli/mv.spec.md § 2.11.2 Statuses kept
test "a section moved where its status on a platform would differ gets the status it had" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    // `clients` is ios, android and windows.
    try s.write("specrail.toml", fixture.clients_toml);
    // Both have the same scope, but Windows is planned under § 1 only.
    const path = "specs/a.spec.md";
    try s.write(path,
        \\# § 1 Clients
        \\```toml
        \\platforms      = ["clients"]
        \\status_windows = "planned"
        \\```
        \\## § 1.1 Tray
        \\
        \\It MUST sit in the tray.
        \\# § 2 Desktop
        \\```toml
        \\platforms = ["clients"]
        \\```
        \\## § 2.1 Menus
        \\
        \\It MUST show menus.
        \\
    );
    // Tray, planned on Windows, moves where Windows is done; Menus, done on
    // Windows, moves where it is planned. Neither gets a platforms key.
    const tray = try runMv(&s, &.{ path ++ " § 1.1 Tray", path ++ " § 2.2 Tray" });
    try testing.expectEqual(@as(u8, 0), tray.code);
    const menus = try runMv(&s, &.{ path ++ " § 2.1 Menus", path ++ " § 1.1 Menus" });
    try testing.expectEqual(@as(u8, 0), menus.code);
    try sandbox.expectContains(try s.read(path),
        \\## § 2.1 Tray
        \\```toml
        \\status_windows = "planned"
        \\```
        \\
        \\It MUST sit in the tray.
        \\
    );
    try sandbox.expectContains(try s.read(path),
        \\## § 1.1 Menus
        \\```toml
        \\status_windows = "done"
        \\```
        \\
        \\It MUST show menus.
        \\
    );
}

// specrail: verifies specs/cli/mv.spec.md § 2.11.1 Scope kept
test "a section moved out of its scope keeps its cells, with the keys it inherited" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try fixture.clientsProject(&s);
    try expectChecks(&s);
    const path = fixture.clients_path;
    const o = try runMv(&s, &.{ path ++ " § 1.1 Tray", path ++ " § 3.3 Tray" });
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings("", o.stderr);
    try sandbox.expectContains(try s.read(path),
        \\It MUST keep logs.
        \\
        \\## § 3.3 Tray
        \\```toml
        \\platforms        = ["clients"]
        \\excluded_android = "Not on Android"
        \\status_windows   = "planned"
        \\```
        \\
        \\It MUST sit in the tray.
        \\
    );
    try expectChecks(&s);
}

// specrail: verifies specs/cli/mv.spec.md § 2.12 Lost cells
test "a move that would lose cells changes nothing, unless they are to be dropped" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try fixture.clientsProject(&s);
    const path = fixture.clients_path;
    const before = try s.read(path);
    const tray = path ++ " § 1.1 Tray";
    const after_push = path ++ " § 2.1 Push";
    const refused = try runMv(&s, &.{ tray, "--after", after_push });
    try testing.expectEqual(@as(u8, 2), refused.code);
    try sandbox.expectContains(refused.stderr, "specs/clients.spec.md § 1.1 Tray would lose " ++
        "its cells on windows, which its new place does not have; nothing was changed. Give " ++
        "--drop-platforms to move it anyway");
    try testing.expectEqualStrings(before, try s.read(path));
    const dropped = try runMv(&s, &.{ tray, "--after", after_push, "--drop-platforms" });
    try testing.expectEqual(@as(u8, 0), dropped.code);
    try testing.expectEqualStrings(
        "specrail: specs/clients.spec.md § 2.2 Tray drops its cells on windows\n",
        dropped.stderr,
    );
    try sandbox.expectContains(try s.read(path),
        \\## § 2.2 Tray
        \\```toml
        \\platforms        = ["clients"]
        \\excluded_android = "Not on Android"
        \\```
        \\
        \\It MUST sit in the tray.
        \\
    );
    try expectChecks(&s);
}

// specrail: verifies specs/cli/mv.spec.md § 2.13 Changed cells
test "a move says which cells a section gains, and which exclusions no longer apply" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try fixture.clientsProject(&s);
    const path = fixture.clients_path;
    const after_push = path ++ " § 2.1 Push";
    const touch = try runMv(&s, &.{ path ++ " § 1.3 Touch", "--after", after_push });
    try testing.expectEqual(@as(u8, 0), touch.code);
    try testing.expectEqualStrings("specrail: specs/clients.spec.md § 2.2 Touch no longer " ++
        "excludes windows, which its new place does not have\n", touch.stderr);
    try sandbox.expectContains(try s.read(path),
        \\## § 2.2 Touch
        \\```toml
        \\platforms        = ["clients"]
        \\excluded_android = "Not on Android"
        \\```
        \\It MUST take touch.
        \\
    );
    try expectChecks(&s);
    // A section without a scope takes the scope of its new place.
    const health = try runMv(&s, &.{ path ++ " § 3.1 Health", "--after", after_push });
    try testing.expectEqual(@as(u8, 0), health.code);
    try testing.expectEqualStrings(
        "specrail: specs/clients.spec.md § 2.2 Health gains cells on ios, android\n",
        health.stderr,
    );
    try sandbox.expectContains(try s.read(path), "## § 2.2 Health\n\nIt MUST report health.\n");
}

// specrail: verifies specs/cli/mv.spec.md § 2.13 Changed cells
test "a move takes out a name in platforms that stands for no platform at the new place" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml",
        \\spec_root = "specs"
        \\
        \\[[platforms]]
        \\name    = "ios"
        \\include = ["ios/**"]
        \\
        \\[[platforms]]
        \\name    = "windows"
        \\include = ["windows/**"]
        \\
    );
    // Touch is required on iOS alone, so under § 1 it loses no cell, but
    // § 1's scope has no Windows for it to name, or to exclude.
    try s.write("specs/a.spec.md",
        \\# § 1 Phones
        \\```toml
        \\platforms = ["ios"]
        \\```
        \\## § 1.1 Push
        \\
        \\It MUST push.
        \\
        \\# § 2 Touch
        \\```toml
        \\platforms        = ["ios", "windows"]
        \\excluded_windows = "No touch on Windows"
        \\```
        \\It MUST take touch.
        \\
    );
    try s.write("ios/t.swift",
        \\// specrail: verifies specs/a.spec.md § 1.1 Push
        \\// specrail: verifies specs/a.spec.md § 2 Touch
        \\
    );
    try testing.expectEqual(@as(u8, 0), (try s.runAtRoot(&.{"check"})).code);
    const o = try runMv(&s, &.{ "specs/a.spec.md § 2 Touch", "specs/a.spec.md § 1.2 Touch" });
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings("specrail: specs/a.spec.md § 1.2 Touch no longer excludes " ++
        "windows, which its new place does not have\n", o.stderr);
    try testing.expectEqualStrings(
        \\# § 1 Phones
        \\```toml
        \\platforms = ["ios"]
        \\```
        \\## § 1.1 Push
        \\
        \\It MUST push.
        \\
        \\## § 1.2 Touch
        \\```toml
        \\platforms = ["ios"]
        \\```
        \\It MUST take touch.
        \\
    , try s.read("specs/a.spec.md"));
    try testing.expectEqual(@as(u8, 0), (try s.runAtRoot(&.{"check"})).code);
}

// specrail: verifies specs/cli/mv.spec.md § 2.13 Changed cells
test "a move says which cells a section loses, once it has moved it and not before" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml",
        \\spec_root = "specs"
        \\
        \\[[platforms]]
        \\name    = "ios"
        \\include = ["ios/**"]
        \\
        \\[[platforms]]
        \\name    = "windows"
        \\include = ["windows/**"]
        \\
    );
    const before =
        \\# § 1 Phones
        \\```toml
        \\platforms = ["ios"]
        \\```
        \\## § 1.1 Push
        \\
        \\It MUST push.
        \\
        \\# § 2 Share
        \\```toml
        \\platforms = ["ios", "windows"]
        \\```
        \\It MUST share.
        \\
    ;
    try s.write("specs/a.spec.md", before);
    const share = "specs/a.spec.md § 2 Share";
    const args = [_][]const u8{ share, "specs/a.spec.md § 1.2 Share", "--drop-platforms" };
    // Something already at the spec file's temporary path stops the move.
    try s.write("specs/.a.spec.md.0.specrail-tmp/blocker", "");
    const stopped = try runMv(&s, &args);
    try testing.expectEqual(@as(u8, 2), stopped.code);
    try testing.expect(std.mem.find(u8, stopped.stderr, "cells") == null);
    try testing.expectEqualStrings(before, try s.read("specs/a.spec.md"));
    try s.tmp.dir.deleteTree(testing.io, "specs/.a.spec.md.0.specrail-tmp");
    const moved = try runMv(&s, &args);
    try testing.expectEqual(@as(u8, 0), moved.code);
    // Share was § 2, and is § 1.2 now.
    try testing.expectEqualStrings(
        "specrail: specs/a.spec.md § 1.2 Share drops its cells on windows\n",
        moved.stderr,
    );
    try sandbox.expectContains(try s.read("specs/a.spec.md"), "\n## § 1.2 Share\n");
}

// specrail: verifies specs/cli/mv.spec.md § 2.13 Changed cells
test "a move names each section of a subtree whose own cells change, and no other" {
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
        \\[[platforms]]
        \\name    = "windows"
        \\include = ["windows/**"]
        \\
    );
    // Server and Health have no scope, so they gain the cells of § 1's, and
    // Push keeps what it has. Share loses its cell on Windows, and Sheet,
    // which has the scope of Share, loses it too.
    try s.write("specs/a.spec.md",
        \\# § 1 Mobile
        \\```toml
        \\platforms = ["android", "ios"]
        \\```
        \\## § 1.1 Menu
        \\
        \\It MUST open.
        \\
        \\# § 2 Server
        \\
        \\## § 2.1 Health
        \\
        \\It MUST be healthy.
        \\
        \\## § 2.2 Push
        \\```toml
        \\platforms = ["ios"]
        \\```
        \\It MUST push.
        \\
        \\## § 2.3 Share
        \\```toml
        \\platforms = ["ios", "windows"]
        \\```
        \\### § 2.3.1 Sheet
        \\
        \\It MUST share.
        \\
    );
    const args = [_][]const u8{
        "specs/a.spec.md § 2 Server",
        "specs/a.spec.md § 1.2 Server",
        "--drop-platforms",
    };
    const o = try runMv(&s, &args);
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings(
        \\specrail: specs/a.spec.md § 1.2 Server gains cells on android, ios
        \\specrail: specs/a.spec.md § 1.2.1 Health gains cells on android, ios
        \\specrail: specs/a.spec.md § 1.2.3 Share drops its cells on windows
        \\specrail: specs/a.spec.md § 1.2.3.1 Sheet drops its cells on windows
        \\
    , o.stderr);
}

// specrail: verifies specs/cli/mv.spec.md § 2.13 Changed cells
test "a section moved back keeps its scope, and loses the exclusion its place makes for it" {
    // Found by fuzzing: the section's scope was the same at its new place,
    // so mv kept its block as it was, with an exclusion check reports there.
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try fixture.clientsProject(&s);
    const path = fixture.clients_path;
    const out = try runMv(&s, &.{ path ++ " § 1.2 Menus", "--after", path ++ " § 3.1 Health" });
    try testing.expectEqual(@as(u8, 0), out.code);
    try sandbox.expectContains(try s.read(path),
        \\## § 3.2 Menus
        \\```toml
        \\platforms        = ["clients"]
        \\excluded_android = "Not on Android"
        \\status_windows   = "planned"
        \\```
        \\
        \\It MUST show menus.
        \\
    );
    try expectChecks(&s);
    const back = try runMv(&s, &.{ path ++ " § 3.2 Menus", "--after", path ++ " § 1.1 Tray" });
    try testing.expectEqual(@as(u8, 0), back.code);
    try testing.expectEqualStrings("specrail: specs/clients.spec.md § 1.2 Menus no longer " ++
        "excludes android, which its new place does not have\n", back.stderr);
    try sandbox.expectContains(try s.read(path),
        \\## § 1.2 Menus
        \\```toml
        \\platforms      = ["clients"]
        \\status_windows = "planned"
        \\```
        \\
        \\It MUST show menus.
        \\
    );
    try expectChecks(&s);
}

// specrail: verifies specs/cli/mv.spec.md § 2.13 Changed cells
test "an exclusion check reports already stays in a section the move does not change" {
    // Found by fuzzing: mv took such an exclusion out of a section it did
    // not move, in a file it rewrote.
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try fixture.clientsProject(&s);
    const path = fixture.clients_path;
    const tray = "## § 1.1 Tray\n";
    const stale = tray ++ "```toml\nexcluded_android = \"Never on Android\"\n```\n";
    const text = try std.mem.replaceOwned(u8, testing.allocator, try s.read(path), tray, stale);
    defer testing.allocator.free(text);
    try s.write(path, text);
    const o = try runMv(&s, &.{ path ++ " § 3.1 Health", "--after", path ++ " § 3.2 Logs" });
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings("", o.stderr);
    try sandbox.expectContains(try s.read(path), stale);
}

// specrail: verifies specs/cli/mv.spec.md § 4.4 Sections kept
test "a --- moved into a file without a separator stops mv" {
    // Found by fuzzing: the --- became the new file's separator, and the
    // section moved there its context.
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const ruled = "Context.\n\n---\n\n# § 1 One\n\nIt MUST work.\n\n---\n\nMore.\n";
    try s.write("specs/ruled.spec.md", ruled);
    const o = try runMv(&s, &.{ "specs/ruled.spec.md § 1 One", "specs/new.spec.md § 1 One" });
    try testing.expectEqual(@as(u8, 2), o.code);
    try sandbox.expectContains(o.stderr, "would become its separator");
    try testing.expectEqualStrings(ruled, try s.read("specs/ruled.spec.md"));
    try testing.expect(!s.exists("specs/new.spec.md"));
}

// specrail: verifies specs/cli/mv.spec.md § 4.1 Unparseable files
test "a dependency entry mv cannot rewrite stops it, rather than going stale" {
    // Found by fuzzing: the entry sat in a metadata block that is never
    // closed, which check reads and mv skipped.
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const entry = "dependencies = [\"" ++ login_path ++ " § 1.2 Google\"]\n";
    const broken = "# § 1 Waits too\n```toml\n" ++ entry;
    try s.write("specs/broken.spec.md", broken);
    const google = login_path ++ " § 1.2 Google";
    const retitled = try runMv(&s, &.{ google, login_path ++ " § 1.2 Gmail" });
    try testing.expectEqual(@as(u8, 1), retitled.code);
    try sandbox.expectContains(retitled.stderr, "specs/broken.spec.md has errors");
    const moved = try runMv(&s, &.{ login_path, "specs/identity/login.spec.md" });
    try testing.expectEqual(@as(u8, 1), moved.code);
    try testing.expectEqualStrings(broken, try s.read("specs/broken.spec.md"));
    try expectUnchanged(&s);
}

// specrail: verifies specs/cli/mv.spec.md § 4.1 Unparseable files
test "a spec file that ends inside an unclosed code block is not rewritten" {
    // Found by fuzzing: the section that held the open block took it along,
    // and the sections after it in its new file became code.
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const open = "# § 1 Open\n\n```zig\nconst a = 1;\n";
    try s.write("specs/open.spec.md", open);
    const open_section = "specs/open.spec.md § 1 Open";
    const logout = login_path ++ " § 2 Logout";
    const out = try runMv(&s, &.{ open_section, "--before", logout });
    try testing.expectEqual(@as(u8, 1), out.code);
    try sandbox.expectContains(out.stderr, "this code block is never closed");
    const in = try runMv(&s, &.{ logout, "--after", open_section });
    try testing.expectEqual(@as(u8, 1), in.code);
    try testing.expectEqualStrings(open, try s.read("specs/open.spec.md"));
    try expectUnchanged(&s);
}

// specrail: verifies specs/cli/mv.spec.md § 2.9 Next to itself
test "a section is inside another by its heading level, whatever its number" {
    // Found by fuzzing, in swap: in a file numbered out of order, comparing
    // numbers took a section inside another for one beside it.
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    // § 1.1.1 Two is a level 2 heading below § 5 One, so inside its subtree.
    const odd = "# § 5 One\n\nIt MUST work.\n\n## § 1.1.1 Two\n\nIt MUST work.\n";
    try s.write("specs/odd.spec.md", odd);
    const one = "specs/odd.spec.md § 5 One";
    const next_to = try runMv(&s, &.{ one, "--after", "specs/odd.spec.md § 1.1.1 Two" });
    try testing.expectEqual(@as(u8, 2), next_to.code);
    try sandbox.expectContains(next_to.stderr, "cannot go next to itself or a section inside it");
    try testing.expectEqualStrings(odd, try s.read("specs/odd.spec.md"));
}

// specrail: verifies specs/cli/mv.spec.md § 2.6 Valid destination
test "a destination lies inside the subtree being moved by position, whatever its number" {
    // Found by fuzzing, in swap: in a file numbered out of order, comparing
    // numbers took a section inside another for one beside it.
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const odd = "# § 5 One\n\nIt MUST work.\n\n## § 1.1.1 Two\n\nIt MUST work.\n";
    try s.write("specs/odd.spec.md", odd);
    // Counted as the file is before the move, § 5 One is § 1 by position,
    // so § 1.2 lies inside it.
    const inside = try runMv(&s, &.{ "specs/odd.spec.md § 5 One", "specs/odd.spec.md § 1.2 One" });
    try testing.expectEqual(@as(u8, 2), inside.code);
    try sandbox.expectContains(inside.stderr, "lies inside the subtree being moved");
    try testing.expectEqualStrings(odd, try s.read("specs/odd.spec.md"));
}

// specrail: verifies specs/cli/mv.spec.md § 2.9 Next to itself
test "a section cannot go next to itself or a section inside it" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const login_section = login_path ++ " § 1 Login";
    const itself = try runMv(&s, &.{ login_section, "--before", login_section });
    try testing.expectEqual(@as(u8, 2), itself.code);
    const child = try runMv(&s, &.{ login_section, "--after", login_path ++ " § 1.2 Google" });
    try testing.expectEqual(@as(u8, 2), child.code);
    try sandbox.expectContains(child.stderr, "next to itself or a section inside it");
    try expectUnchanged(&s);
}

// specrail: verifies specs/cli/mv.spec.md § 3.1 Missing directories
test "mv creates the directories a destination needs" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const logout = login_path ++ " § 2 Logout";
    const section = try runMv(&s, &.{ logout, "specs/split/deeper/logout.spec.md § 1 Logout" });
    try testing.expectEqual(@as(u8, 0), section.code);
    const created = try s.read("specs/split/deeper/logout.spec.md");
    try testing.expectEqualStrings("# § 1 Logout\n\nIt MUST log out.\n", created);
    const file = try runMv(&s, &.{ "specs/auth.spec.md", "specs/a/b/identity.spec.md" });
    try testing.expectEqual(@as(u8, 0), file.code);
    try testing.expectEqualStrings("Auth context.\n", try s.read("specs/a/b/identity.spec.md"));
    try testing.expect(s.exists("specs/a/b/identity/login.spec.md"));
    const reference = "// specrail: verifies specs/a/b/identity/login.spec.md § 1.1 Password\n";
    try sandbox.expectContains(try s.read("src/t.zig"), reference);
    try expectChecks(&s);
}

// specrail: verifies specs/cli/mv.spec.md § 3.2 Below the spec root
test "mv refuses paths that are absolute, climb out with .., or leave the spec root" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const logout = login_path ++ " § 2 Logout";
    const refused = [_][2][]const u8{
        .{ logout, "../outside.spec.md § 1 Logout" },
        .{ logout, "specs/../../outside.spec.md § 1 Logout" },
        .{ logout, "/outside.spec.md § 1 Logout" },
        .{ logout, "docs/outside.spec.md § 1 Logout" },
        .{ "specs/../specs/auth/login.spec.md § 2 Logout", "specs/x.spec.md § 1 Logout" },
        .{ "specs/auth.spec.md", "../identity.spec.md" },
        .{ "specs/auth.spec.md", "/identity.spec.md" },
        .{ "specs/auth.spec.md", "src/identity.spec.md" },
        .{ "specs/auth", "specs/../../identity" },
        .{ "src", "specs/src" },
    };
    for (refused) |args| {
        const o = try runMv(&s, &args);
        try testing.expectEqual(@as(u8, 2), o.code);
        try testing.expectEqualStrings("", o.stdout);
    }
    try expectUnchanged(&s);
    try testing.expect(!s.exists("docs"));
}

// specrail: verifies specs/cli/mv.spec.md § 3.4 Nested projects
test "mv refuses a destination in a nested project" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    try s.write("specs/vendor/specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/vendor/specs/root.spec.md", "Vendor context.\n");
    const logout = login_path ++ " § 2 Logout";
    const refused = [_][2][]const u8{
        .{ logout, "specs/vendor/specs/logout.spec.md § 1 Logout" },
        .{ "specs/auth.spec.md", "specs/vendor/specs/auth.spec.md" },
        .{ "specs/auth", "specs/vendor/auth" },
    };
    for (refused) |args| {
        const o = try runMv(&s, &args);
        try testing.expectEqual(@as(u8, 2), o.code);
        try testing.expectEqualStrings("", o.stdout);
        try sandbox.expectContains(o.stderr, "specs/vendor, a nested project");
    }
    try expectUnchanged(&s);
    try testing.expect(!s.exists("specs/vendor/specs/logout.spec.md"));
    try testing.expect(!s.exists("specs/vendor/auth"));
}

// specrail: verifies specs/cli/mv.spec.md § 3.3 Symbolic links
test "mv refuses to move, create or write through a symbolic link" {
    var outside = try sandbox.Sandbox.init();
    defer outside.deinit();
    try outside.write("linked.zig", "// specrail: verifies specs/auth/login.spec.md § 2 Logout\n");
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    try s.symlink(outside.root, "specs/elsewhere");
    const logout = login_path ++ " § 2 Logout";
    const created = try runMv(&s, &.{ logout, "specs/elsewhere/logout.spec.md § 1 Logout" });
    try testing.expectEqual(@as(u8, 2), created.code);
    try sandbox.expectContains(created.stderr, "specs/elsewhere is a symbolic link");
    const moved = try runMv(&s, &.{ "specs/auth.spec.md", "specs/elsewhere/auth.spec.md" });
    try testing.expectEqual(@as(u8, 2), moved.code);
    try testing.expect(!outside.exists("logout.spec.md"));
    try testing.expect(!outside.exists("auth.spec.md"));
    const target = try std.Io.Dir.path.join(testing.allocator, &.{ outside.root, "linked.zig" });
    defer testing.allocator.free(target);
    try s.symlink(target, "src/linked.zig");
    const written = try runMv(&s, &.{ logout, login_path ++ " § 2 Sign out" });
    try testing.expectEqual(@as(u8, 2), written.code);
    try sandbox.expectContains(written.stderr, "src/linked.zig is a symbolic link");
    const untouched = "// specrail: verifies specs/auth/login.spec.md § 2 Logout\n";
    try testing.expectEqualStrings(untouched, try outside.read("linked.zig"));
    try expectUnchanged(&s);
}

// specrail: verifies specs/cli/mv.spec.md § 4.1 Unparseable files
test "mv refuses to rewrite a spec file with two sections of one number and title" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const twice = "# § 1 Twice\n\nIt MUST be one.\n\n# § 1 Twice\n\nIt MUST be the other.\n";
    try s.write("specs/twice.spec.md", twice);
    const logout = login_path ++ " § 2 Logout";
    const o = try runMv(&s, &.{ logout, "specs/twice.spec.md § 2 Logout" });
    try testing.expectEqual(@as(u8, 1), o.code);
    try sandbox.expectContains(o.stderr, "specrail: specs/twice.spec.md has errors that keep mv " ++
        "from rewriting it:\n");
    try sandbox.expectContains(o.stderr, "specs/twice.spec.md:5:1: error: duplicate section § 1 " ++
        "Twice");
    try testing.expectEqualStrings(twice, try s.read("specs/twice.spec.md"));
    try expectUnchanged(&s);
}

// specrail: verifies specs/cli/mv.spec.md § 4.1 Unparseable files
test "mv refuses to rewrite a spec file whose section tree is broken" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const broken = "## § 1 Deep\n\nIt MUST be deep.\n";
    try s.write("specs/broken.spec.md", broken);
    const deep = "specs/broken.spec.md § 1 Deep";
    const in_source = try runMv(&s, &.{ deep, "specs/broken.spec.md § 1 Deeper" });
    try testing.expectEqual(@as(u8, 1), in_source.code);
    try sandbox.expectContains(in_source.stderr, "must be level 1");
    const logout = login_path ++ " § 2 Logout";
    const in_destination = try runMv(&s, &.{ logout, "specs/broken.spec.md § 2 Logout" });
    try testing.expectEqual(@as(u8, 1), in_destination.code);
    const with_dependency = "## § 1 Deep\n```toml\ndependencies = [\"" ++ login_path ++
        " § 2 Logout\"]\n```\nIt MUST be deep.\n";
    try s.write("specs/broken.spec.md", with_dependency);
    const naming = try runMv(&s, &.{ logout, login_path ++ " § 2 Sign out" });
    try testing.expectEqual(@as(u8, 1), naming.code);
    try testing.expectEqualStrings(with_dependency, try s.read("specs/broken.spec.md"));
    try expectUnchanged(&s);
}

// specrail: verifies specs/cli/mv.spec.md § 4.3 Failed writes
test "when a file cannot be written, mv changes nothing and cleans up" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    // A retitle writes the spec file first and then src/t.zig. Something
    // already at src/t.zig's temporary path makes the second write fail
    // after the first is staged.
    try s.write("src/.t.zig.1.specrail-tmp/blocker", "");
    const o = try runMv(&s, &.{ login_path ++ " § 2 Logout", login_path ++ " § 2 Sign out" });
    try testing.expectEqual(@as(u8, 2), o.code);
    try sandbox.expectContains(o.stderr, "cannot write src/t.zig");
    try sandbox.expectContains(o.stderr, "nothing was changed");
    try expectUnchanged(&s);
    try testing.expect(!s.exists("specs/auth/.login.spec.md.0.specrail-tmp"));
    try testing.expect(s.exists("src/.t.zig.1.specrail-tmp/blocker"));
}

// specrail: verifies specs/cli/mv.spec.md § 2.12 Lost cells
test "given --drop-platforms, a move takes out the names a section loses, but never all its cells" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try fixture.clientsProject(&s);
    const desktop =
        \\# § 1 Desktop
        \\```toml
        \\platforms = ["windows"]
        \\```
        \\## § 1.1 Print
        \\
        \\It MUST print.
        \\# § 2 Share
        \\```toml
        \\platforms = ["ios", "windows"]
        \\```
        \\It MUST share.
        \\
    ;
    try s.write("specs/desktop.spec.md", desktop);
    const clients = try s.read(fixture.clients_path);
    // § 2 Mobile, which Push is in, has iOS and Android.
    const after_push = fixture.clients_path ++ " § 2.1 Push";
    const print = "specs/desktop.spec.md § 1.1 Print";
    const all = try s.runAtRoot(&.{ "mv", print, "--after", after_push, "--drop-platforms" });
    try testing.expectEqual(@as(u8, 2), all.code);
    try testing.expectEqualStrings("specrail: specs/desktop.spec.md § 1.1 Print would lose its " ++
        "cells on windows, all it has; nothing was changed\n", all.stderr);
    try testing.expectEqualStrings(desktop, try s.read("specs/desktop.spec.md"));
    try testing.expectEqualStrings(clients, try s.read(fixture.clients_path));
    const share = "specs/desktop.spec.md § 2 Share";
    const some = try s.runAtRoot(&.{ "mv", share, "--after", after_push, "--drop-platforms" });
    try testing.expectEqual(@as(u8, 0), some.code);
    try testing.expectEqualStrings(
        "specrail: specs/clients.spec.md § 2.2 Share drops its cells on windows\n",
        some.stderr,
    );
    try sandbox.expectContains(try s.read(fixture.clients_path),
        \\## § 2.2 Share
        \\```toml
        \\platforms = ["ios"]
        \\```
        \\It MUST share.
        \\
    );
}

// specrail: verifies specs/cli/mv.spec.md § 4.3 Failed writes
test "when a file cannot be written, mv moves no file and replaces none" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try fixture.authProject(&s);
    const other = try s.read("specs/other.spec.md");
    const t = try s.read("src/t.zig");
    // Moving specs/auth.spec.md moves specs/auth/ along, and rewrites
    // specs/other.spec.md and then src/t.zig. Something already at src/t.zig's
    // temporary path makes the second write fail after the first is staged.
    try s.write("src/.t.zig.1.specrail-tmp/blocker", "");
    const o = try s.runAtRoot(&.{ "mv", "specs/auth.spec.md", "specs/identity.spec.md" });
    try testing.expectEqual(@as(u8, 2), o.code);
    try sandbox.expectContains(o.stderr, "cannot write src/t.zig");
    try sandbox.expectContains(o.stderr, "nothing was changed");
    try testing.expect(!s.exists("specs/identity.spec.md"));
    try testing.expect(!s.exists("specs/identity"));
    try testing.expectEqualStrings("Auth context.\n", try s.read("specs/auth.spec.md"));
    try testing.expectEqualStrings(fixture.login, try s.read(fixture.login_path));
    try testing.expectEqualStrings(other, try s.read("specs/other.spec.md"));
    try testing.expectEqualStrings(t, try s.read("src/t.zig"));
    try testing.expect(!s.exists("specs/.other.spec.md.0.specrail-tmp"));
    // With nothing in the way, the same command moves both and replaces both.
    try s.tmp.dir.deleteTree(testing.io, "src/.t.zig.1.specrail-tmp");
    const done = try s.runAtRoot(&.{ "mv", "specs/auth.spec.md", "specs/identity.spec.md" });
    try testing.expectEqual(@as(u8, 0), done.code);
    try testing.expect(!s.exists("specs/auth.spec.md"));
    try testing.expect(!s.exists("specs/auth"));
    try testing.expectEqualStrings("Auth context.\n", try s.read("specs/identity.spec.md"));
    try testing.expectEqualStrings(fixture.login, try s.read("specs/identity/login.spec.md"));
    const entry = "dependencies = [\"specs/identity/login.spec.md § 1.2 Google\"]\n";
    try sandbox.expectContains(try s.read("specs/other.spec.md"), entry);
    const reference = "// specrail: verifies specs/identity/login.spec.md § 2 Logout\n";
    try sandbox.expectContains(try s.read("src/t.zig"), reference);
}

// specrail: verifies specs/cli/mv.spec.md § 4.3 Failed writes
test "whichever file cannot be written, mv has moved or replaced no other yet" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    // The file that moves names itself, so its content changes too.
    const before = [_][2][]const u8{
        .{
            "specs/a.spec.md",
            "# § 1 One\n\nIt MUST be one.\n\n# § 2 Two\n```toml\n" ++
                "dependencies = [\"specs/a.spec.md § 1 One\"]\n```\nIt MUST be two.\n",
        },
        .{
            "specs/b.spec.md",
            "# § 1 Waits\n```toml\ndependencies = [\"specs/a.spec.md § 1 One\"]\n```\n" ++
                "It MUST wait.\n",
        },
        .{ "src/t.zig", "// specrail: verifies specs/a.spec.md § 2 Two\n" },
    };
    for (before) |file| try s.write(file[0], file[1]);
    // Each file's new content is written beside it first. Something already
    // at that temporary path makes the write of one of the three fail.
    const temporaries = [_][]const u8{
        "specs/.a.spec.md.0.specrail-tmp",
        "specs/.b.spec.md.1.specrail-tmp",
        "src/.t.zig.2.specrail-tmp",
    };
    for (temporaries) |temporary| {
        try s.write(try arena.print("{s}/blocker", .{temporary}), "");
        const o = try runMv(&s, &.{ "specs/a.spec.md", "specs/c.spec.md" });
        try testing.expectEqual(@as(u8, 2), o.code);
        try sandbox.expectContains(o.stderr, "cannot write ");
        // All three are as they were, and where they were: none was moved or
        // replaced before the failure.
        for (before) |file| try testing.expectEqualStrings(file[1], try s.read(file[0]));
        try testing.expect(!s.exists("specs/c.spec.md"));
        try s.tmp.dir.deleteTree(testing.io, temporary);
    }
    // With nothing in the way, mv moves the one and replaces the others.
    const done = try runMv(&s, &.{ "specs/a.spec.md", "specs/c.spec.md" });
    try testing.expectEqual(@as(u8, 0), done.code);
    try testing.expect(!s.exists("specs/a.spec.md"));
    const own = "dependencies = [\"specs/c.spec.md § 1 One\"]\n";
    try sandbox.expectContains(try s.read("specs/c.spec.md"), own);
    try sandbox.expectContains(try s.read("specs/b.spec.md"), own);
    const follows = "// specrail: verifies specs/c.spec.md § 2 Two\n";
    try testing.expectEqualStrings(follows, try s.read("src/t.zig"));
}

// specrail: verifies specs/format/spec-files.spec.md § 3.7 Title comparison
test "mv matches a title byte for byte, after trimming the whitespace around it" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try fixture.authProject(&s);
    const sign_out = fixture.login_path ++ " § 2 Sign out";
    const lower = try s.runAtRoot(&.{ "mv", fixture.login_path ++ " § 2 logout", sign_out });
    try testing.expectEqual(@as(u8, 1), lower.code);
    try testing.expectEqualStrings("specrail: stale source § 2 logout: specs/auth/login.spec.md " ++
        "has § 2 Logout\n", lower.stderr);
    try testing.expectEqualStrings(fixture.login, try s.read(fixture.login_path));
    const spaced = fixture.login_path ++ " § 2 \tLogout  ";
    const trimmed = try s.runAtRoot(&.{ "mv", spaced, sign_out });
    try testing.expectEqual(@as(u8, 0), trimmed.code);
    try sandbox.expectContains(try s.read(fixture.login_path), "\n# § 2 Sign out\n");
}

// ---------------------------------------------------------------- fuzz tests

const fuzzing = @import("../testing/fuzzing.zig");
const fuzzed = edit.fuzzed;

// specrail: verifies specs/format/links.spec.md § 6.5.2 mv
test "mv rewrites the section links that name a section it retitles, and nothing else" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/a.spec.md",
        \\# § 1 One
        \\
        \\A Bee MUST  buzz, as [specs/b.spec.md § 2 Bee](b.spec.md#-2-bee) says.
        \\A Wasp MUST not: [specs/b.spec.md § 1 Wasp](b.spec.md#-1-wasp).
        \\
    );
    try s.write("specs/b.spec.md",
        \\# § 1 Wasp
        \\
        \\It MUST sting, unlike a Bee, [§ 2 Bee](#-2-bee).
        \\
        \\# § 2 Bee
        \\
        \\A Bee MUST buzz.
        \\
    );
    const o = try runMv(&s, &.{ "specs/b.spec.md § 2 Bee", "specs/b.spec.md § 2 Hive" });
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings(
        \\# § 1 One
        \\
        \\A Bee MUST  buzz, as [specs/b.spec.md § 2 Hive](b.spec.md#-2-hive) says.
        \\A Wasp MUST not: [specs/b.spec.md § 1 Wasp](b.spec.md#-1-wasp).
        \\
    , try s.read("specs/a.spec.md"));
    try testing.expectEqualStrings(
        \\# § 1 Wasp
        \\
        \\It MUST sting, unlike a Bee, [§ 2 Hive](#-2-hive).
        \\
        \\# § 2 Hive
        \\
        \\A Bee MUST buzz.
        \\
    , try s.read("specs/b.spec.md"));
}

// specrail: verifies specs/format/links.spec.md § 6.5.2 mv
test "mv rewrites the section links that name a section it moves, or renumbers by moving it" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/a.spec.md",
        \\# § 1 One
        \\
        \\A Bee MUST  buzz, as [specs/b.spec.md § 2 Bee](b.spec.md#-2-bee) says.
        \\A Wasp MUST not: [specs/b.spec.md § 1 Wasp](b.spec.md#-1-wasp).
        \\
    );
    try s.write("specs/b.spec.md",
        \\# § 1 Wasp
        \\
        \\It MUST sting.
        \\
        \\# § 2 Bee
        \\
        \\It MUST buzz, unlike [§ 1 Wasp](#-1-wasp).
        \\
    );
    // Wasp moves to another file, which leaves Bee as § 1 of this one.
    const o = try runMv(&s, &.{ "specs/b.spec.md § 1 Wasp", "specs/c.spec.md § 1 Wasp" });
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings(
        \\# § 1 One
        \\
        \\A Bee MUST  buzz, as [specs/b.spec.md § 1 Bee](b.spec.md#-1-bee) says.
        \\A Wasp MUST not: [specs/c.spec.md § 1 Wasp](c.spec.md#-1-wasp).
        \\
    , try s.read("specs/a.spec.md"));
    try testing.expectEqualStrings(
        \\# § 1 Bee
        \\
        \\It MUST buzz, unlike [specs/c.spec.md § 1 Wasp](c.spec.md#-1-wasp).
        \\
    , try s.read("specs/b.spec.md"));
}

// specrail: verifies specs/format/links.spec.md § 6.8 Targets kept
test "a target that was right before mv moves a section or a file is right after" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    // § 1.1 Notes and § 11 Notes make the same anchor, so the second gets a
    // suffix, until the first has another number.
    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    try text.writer.writeAll("# § 1 One\n\n## § 1.1 Notes\n\nIt MUST note.\n\n" ++
        "## § 1.2 Other\n\nIt MUST work.\n");
    for (2..11) |n| try text.writer.print("\n# § {d} Part\n\nIt MUST work.\n", .{n});
    try text.writer.writeAll("\n# § 11 Notes\n\nIt MUST end.\n");
    try s.write("specs/b.spec.md", text.written());
    try s.write("specs/c.spec.md",
        \\# § 1 See
        \\
        \\It MUST see [specs/b.spec.md § 11 Notes](b.spec.md#-11-notes-1).
        \\It MUST read [specs/b.spec.md](b.spec.md).
        \\
    );
    const notes = "specs/b.spec.md § 1.1 Notes";
    const section = try runMv(&s, &.{ notes, "--after", "specs/b.spec.md § 1.2 Other" });
    try testing.expectEqual(@as(u8, 0), section.code);
    try testing.expectEqualStrings(
        \\# § 1 See
        \\
        \\It MUST see [specs/b.spec.md § 11 Notes](b.spec.md#-11-notes).
        \\It MUST read [specs/b.spec.md](b.spec.md).
        \\
    , try s.read("specs/c.spec.md"));
    // A target starts from the directory of the file its link is in.
    const file = try runMv(&s, &.{ "specs/c.spec.md", "specs/x/c.spec.md" });
    try testing.expectEqual(@as(u8, 0), file.code);
    try testing.expectEqualStrings(
        \\# § 1 See
        \\
        \\It MUST see [specs/b.spec.md § 11 Notes](../b.spec.md#-11-notes).
        \\It MUST read [specs/b.spec.md](../b.spec.md).
        \\
    , try s.read("specs/x/c.spec.md"));
}

// specrail: verifies specs/format/links.spec.md § 6.6 Paths across files
test "a section moved to another file takes its links' paths along, and theirs" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.linking();
    const o = try runMv(&s, &.{ "specs/a.spec.md § 2 Two", "specs/b.spec.md § 3 Two" });
    try testing.expectEqual(@as(u8, 0), o.code);
    const a = try s.read("specs/a.spec.md");
    const b = try s.read("specs/b.spec.md");
    // A link to it from the file it left gains the path; one from the file
    // it lands in loses it; and its own link to the file it left gains it.
    try sandbox.expectContains(a, "as [specs/b.spec.md § 3 Two](b.spec.md#-3-two) and");
    try sandbox.expectContains(b, "It MUST buzz, after [§ 3 Two](#-3-two).");
    try sandbox.expectContains(b, "unlike [specs/a.spec.md § 1 One](a.spec.md#-1-one).");
    try expectChecks(&s);
}

// specrail: verifies specs/format/links.spec.md § 6.7 File links follow files
test "mv rewrites the path of each file link to a spec file it moves" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.linking();
    const o = try runMv(&s, &.{ "specs/b.spec.md", "specs/sub/c.spec.md" });
    try testing.expectEqual(@as(u8, 0), o.code);
    const a = try s.read("specs/a.spec.md");
    try sandbox.expectContains(a, "Context, see [specs/sub/c.spec.md](sub/c.spec.md).");
    try sandbox.expectContains(a, "[specs/sub/c.spec.md § 2 Bee](sub/c.spec.md#-2-bee)");
    // The moved file's own links start from its new directory.
    try sandbox.expectContains(try s.read("specs/sub/c.spec.md"), "(../a.spec.md#-2-two)");
    try expectChecks(&s);
}

// specrail: verifies specs/format/links.spec.md § 9.8.2 mv
test "mv rewrites the links in reasons that name a section it retitles or renumbers" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.reasoning();
    const hive = try runMv(&s, &.{ "specs/b.spec.md § 2 Bee", "specs/b.spec.md § 2 Hive" });
    try testing.expectEqual(@as(u8, 0), hive.code);
    const a = try s.read("specs/a.spec.md");
    try sandbox.expectContains(a, "\"[§ 2 Two] and [specs/b.spec.md § 2 Hive] cover it, as ");
    // § 2 Two goes before § 1 One, which renumbers both.
    const one = "specs/a.spec.md § 1 One";
    const first = try runMv(&s, &.{ "specs/a.spec.md § 2 Two", "--before", one });
    try testing.expectEqual(@as(u8, 0), first.code);
    const after = try s.read("specs/a.spec.md");
    try sandbox.expectContains(after, "unjudged = \"unlike [§ 2 One]\"");
    try sandbox.expectContains(after, "unjudged = \"[§ 1 Two] and ");
    const b = try s.read("specs/b.spec.md");
    try sandbox.expectContains(b, "unjudged = 'after [specs/a.spec.md § 1 Two]'");
    try expectChecks(&s);
}

// specrail: verifies specs/format/links.spec.md § 9.8.2 mv
test "a section mv moves to another file takes each link to it in a reason along" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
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
    );
    // A reason of each kind, two links in one of them, and one in the file
    // that Bee leaves, which names it without a path.
    try s.write("specs/a.spec.md",
        \\# § 1 One
        \\```toml
        \\platforms        = ["android", "ios"]
        \\excluded_android = "[specs/b.spec.md § 1 Bee] covers it, not [specs/b.spec.md § 2 Ant]"
        \\unjudged_ios     = '[specs/b.spec.md § 1 Bee] and [specs/b.spec.md § 1 Bee] again'
        \\```
        \\It MUST hold.
        \\
    );
    try s.write("specs/b.spec.md",
        \\# § 1 Bee
        \\
        \\It MUST buzz.
        \\
        \\# § 2 Ant
        \\```toml
        \\unjudged = "as [§ 1 Bee] is"
        \\```
        \\It MUST dig.
        \\
    );
    const o = try runMv(&s, &.{ "specs/b.spec.md § 1 Bee", "specs/c.spec.md § 1 Hive" });
    try testing.expectEqual(@as(u8, 0), o.code);
    // Bee is § 1 Hive in another file, and Ant, left alone, is § 1.
    try testing.expectEqualStrings(
        \\# § 1 One
        \\```toml
        \\platforms        = ["android", "ios"]
        \\excluded_android = "[specs/c.spec.md § 1 Hive] covers it, not [specs/b.spec.md § 1 Ant]"
        \\unjudged_ios     = '[specs/c.spec.md § 1 Hive] and [specs/c.spec.md § 1 Hive] again'
        \\```
        \\It MUST hold.
        \\
    , try s.read("specs/a.spec.md"));
    try testing.expectEqualStrings(
        \\# § 1 Ant
        \\```toml
        \\unjudged = "as [specs/c.spec.md § 1 Hive] is"
        \\```
        \\It MUST dig.
        \\
    , try s.read("specs/b.spec.md"));
}

// specrail: verifies specs/format/links.spec.md § 9.8.6 Moved spec files
test "mv rewrites the path of each link in a reason to a spec file it moves" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.reasoning();
    const o = try runMv(&s, &.{ "specs/b.spec.md", "specs/sub/c.spec.md" });
    try testing.expectEqual(@as(u8, 0), o.code);
    const says = "[§ 2 Two] and [specs/sub/c.spec.md § 2 Bee] cover it, " ++
        "as [specs/sub/c.spec.md] says";
    try sandbox.expectContains(try s.read("specs/a.spec.md"), says);
    try expectChecks(&s);
}

// specrail: verifies specs/format/links.spec.md § 9.9 Reasons across files
test "a section moved to another file takes the paths of the links in its reasons along" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.reasoning();
    const o = try runMv(&s, &.{ "specs/a.spec.md § 2 Two", "specs/b.spec.md § 3 Two" });
    try testing.expectEqual(@as(u8, 0), o.code);
    const a = try s.read("specs/a.spec.md");
    const b = try s.read("specs/b.spec.md");
    try sandbox.expectContains(a, "\"[specs/b.spec.md § 3 Two] and [specs/b.spec.md § 2 Bee] ");
    try sandbox.expectContains(b, "unjudged = 'after [§ 3 Two]'");
    try sandbox.expectContains(b, "unjudged = \"unlike [specs/a.spec.md § 1 One]\"");
    try expectChecks(&s);
}

// specrail: verifies specs/format/links.spec.md § 9.9 Reasons across files
test "an exclusion mv writes onto a section names what it named in the file it came from" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", fixture.clients_toml);
    try s.write("specs/a.spec.md",
        \\# § 1 Clients
        \\```toml
        \\platforms        = ["clients"]
        \\status           = "planned"
        \\excluded_android = "[§ 2 Bar] covers it, as [specs/b.spec.md § 1 Server] says"
        \\```
        \\
        \\## § 1.1 Tray
        \\```toml
        \\unjudged_ios = "see [§ 2 Bar] and [§ 1.1 Tray]"
        \\```
        \\
        \\It MUST sit in the tray.
        \\
        \\## § 1.2 Menus
        \\
        \\It MUST show menus.
        \\
        \\# § 2 Bar
        \\```toml
        \\status = "planned"
        \\```
        \\
        \\It MUST have a bar.
        \\
    );
    try s.write("specs/b.spec.md",
        \\# § 1 Server
        \\```toml
        \\status = "planned"
        \\```
        \\
        \\It MUST serve.
        \\
    );
    try expectChecks(&s);
    // Tray had Android's exclusion from § 1 Clients, and takes it along.
    const o = try runMv(&s, &.{ "specs/a.spec.md § 1.1 Tray", "specs/b.spec.md § 2 Tray" });
    try testing.expectEqual(@as(u8, 0), o.code);
    try sandbox.expectContains(try s.read("specs/b.spec.md"),
        \\# § 2 Tray
        \\```toml
        \\platforms        = ["clients"]
        \\status           = "planned"
        \\excluded_android = "[specs/a.spec.md § 2 Bar] covers it, as [§ 1 Server] says"
        \\unjudged_ios     = "see [specs/a.spec.md § 2 Bar] and [§ 2 Tray]"
        \\```
        \\
    );
    try expectChecks(&s);
}

/// The number after `number` among its siblings: `1.3` after `1.2`.
fn nextSibling(arena: std.mem.Allocator, number: []const u8) ![]const u8 {
    const dot = std.mem.findScalarLast(u8, number, '.');
    const last = number[if (dot) |d| d + 1 else 0..];
    const n = (std.fmt.parseInt(u32, last, 10) catch 0) + 1;
    const parent = if (dot) |d| number[0 .. d + 1] else "";
    return arena.print("{s}{d}", .{ parent, n });
}

/// A destination for a section: in either spec file or a new one, under a
/// section there or after one, often the next free number, with the
/// section's title or another.
fn madeUpDestination(
    smith: *testing.Smith,
    arena: std.mem.Allocator,
    e: *const Editor,
    from: refs.Form,
) ![]const u8 {
    const paths = fuzzing.spec_paths ++ [_][]const u8{"specs/c.spec.md"};
    const path = fuzzing.pick(smith, &paths);
    var number: []const u8 = try arena.print("{d}", .{smith.valueRangeAtMost(u8, 1, 4)});
    if (e.by_path.get(path)) |fi| {
        const sections = e.specs[fi].sections;
        if (sections.len > 0 and smith.boolWeighted(1, 4)) {
            const near = sections[smith.index(sections.len)].number;
            number = if (smith.value(bool))
                try arena.print("{s}.1", .{near})
            else
                try nextSibling(arena, near);
        }
    }
    const title = if (smith.value(bool)) from.title else fuzzing.title(smith);
    return arena.print("{s} {s} {s} {s}", .{ path, refs.section_sign, number, title });
}

/// A request to move or retitle the section `from`.
fn madeUpRequest(
    smith: *testing.Smith,
    arena: std.mem.Allocator,
    e: *const Editor,
    from: []const u8,
) !?Request {
    const form = switch (refs.parseForm(from, .required)) {
        .ok => |f| f,
        .err => return error.TestUnexpectedResult,
    };
    switch (smith.valueRangeAtMost(u8, 0, 3)) {
        0 => {
            const title = fuzzing.title(smith);
            const parts = .{ form.path, refs.section_sign, form.number, title };
            return .{ .from = from, .target = try arena.print("{s} {s} {s} {s}", parts) };
        },
        1 => return .{ .from = from, .target = try madeUpDestination(smith, arena, e, form) },
        else => {
            const near = (try fuzzed.pickSection(smith, arena, e)) orelse return null;
            const placement: Placement = if (smith.value(bool)) .before else .after;
            return .{ .from = from, .target = near, .placement = placement };
        },
    }
}

/// Wherever a section is moved, retitled or placed, every reference and
/// dependency entry that named a section exactly still does, no prose or
/// title is lost, and the section is where mv says, in a file numbered in
/// order.
fn moveAnySection(_: void, smith: *testing.Smith) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before = try fuzzed.madeUp(smith, arena);
    var e = try Editor.fromProject(try fuzzed.context(arena), "mv", before);
    const from = (try fuzzed.pickSection(smith, arena, &e)) orelse return;
    const request = (try madeUpRequest(smith, arena, &e, from)) orelse return;
    plan(&e, request) catch |err| switch (err) {
        // A refusal changes nothing; it only has to say so.
        error.Stopped => return testing.expect(e.status != 0),
        else => |other| return other,
    };
    const after = try fuzzed.applied(arena, &e);
    errdefer {
        const option = if (request.placement) |p| switch (p) {
            .after => "--after ",
            .before => "--before ",
        } else "";
        std.debug.print("mv '{s}' {s}'{s}'\n", .{ request.from, option, request.target });
        fuzzed.show(before, after);
    }
    try fuzzed.expectKept(arena, before, after, &e);
    try testing.expectEqual(@as(usize, 1), e.addresses.items.len);
    const address = e.addresses.items[0];
    const old = refs.parseForm(from, .required).ok;
    const new = refs.parseForm(address, .required).ok;
    // A retitle keeps the numbers as written; a move numbers by position.
    const same_place = std.mem.eql(u8, old.path, new.path) and
        std.mem.eql(u8, old.number, new.number);
    const retitled = request.placement == null and same_place;
    try fuzzed.expectLanded(arena, after, address, if (retitled) .as_written else .by_position);
    // The titles are those before, with the section's own as it is now.
    const old_title = old.title;
    const new_title = new.title;
    var expected: std.ArrayList([]const u8) = .empty;
    errdefer expected.deinit(arena);
    var dropped = false;
    for (try fuzzed.titles(arena, before)) |t| {
        if (!dropped and std.mem.eql(u8, t, old_title)) {
            dropped = true;
            continue;
        }
        try expected.append(arena, t);
    }
    try expected.append(arena, new_title);
    std.mem.sort([]const u8, expected.items, {}, lessThanText);
    const got = try fuzzed.titles(arena, after);
    try testing.expectEqual(expected.items.len, got.len);
    for (expected.items, got) |x, g| try testing.expectEqualStrings(x, g);
    try expectStatusesKept(arena, &e, before, after, .{ .old = old, .new = new });
    // A retitled section's cells are compared without titles.
    const titles: fuzzed.Titles = if (std.mem.eql(u8, old.title, new.title)) .titled else .untitled;
    const cells_before = try fuzzed.cells(arena, before, titles);
    try fuzzed.expectCellsKept(cells_before, try fuzzed.cells(arena, after, titles));
}

/// Expects every section of `after` to have the effective status it had in
/// `before`, the moved section `forms.old` under its new name, `forms.new`.
fn expectStatusesKept(
    arena: std.mem.Allocator,
    e: *const Editor,
    before: project.Project,
    after: project.Project,
    forms: struct { old: refs.Form, new: refs.Form },
) !void {
    const was = (try fuzzed.statuses(arena, before)) orelse return;
    const file = &e.specs[e.by_path.get(forms.old.path) orelse return error.TestUnexpectedResult];
    const top = for (file.sections) |sec| {
        const same_number = std.mem.eql(u8, sec.number, forms.old.number);
        if (same_number and std.mem.eql(u8, sec.title, forms.old.title)) break sec;
    } else return error.TestUnexpectedResult;
    const status = top.effective.name();
    const from_line = try arena.print("{s} {s}", .{ forms.old.title, status });
    const kept = try arena.dupe([]const u8, was);
    for (kept) |*line| {
        if (!std.mem.eql(u8, line.*, from_line)) continue;
        line.* = try arena.print("{s} {s}", .{ forms.new.title, status });
        break;
    }
    std.mem.sort([]const u8, kept, {}, lessThanText);
    try fuzzed.expectStatuses(arena, kept, after);
}

fn lessThanText(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

// specrail: see specs/cli/mv.spec.md § 2.2 Retitle
// specrail: see specs/cli/mv.spec.md § 2.3 Move a section
// specrail: see specs/cli/mv.spec.md § 2.4 Whole subtree
// specrail: see specs/cli/mv.spec.md § 2.8 Before and after
// specrail: see specs/cli/mv.spec.md § 2.10 Status kept
// specrail: see specs/cli/mv.spec.md § 2.11 Cells kept
// specrail: see specs/cli/mv.spec.md § 4.2 Report
test "fuzz: a section moved anywhere keeps what names it, and lands where mv says" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const corpus = try fuzzing.seeds(arena_state.allocator(), &.{});
    try testing.fuzz({}, moveAnySection, .{ .corpus = corpus });
}

/// Wherever a spec file is moved, every reference and dependency entry that
/// named a section exactly still does, at the new path.
fn moveAnySpecFile(_: void, smith: *testing.Smith) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before = try fuzzed.madeUp(smith, arena);
    var e = try Editor.fromProject(try fuzzed.context(arena), "mv", before);
    // The project is in memory, so a destination is new when no file has it.
    const targets = [_][]const u8{ "specs/c.spec.md", "specs/deep/a.spec.md", "specs/a/b.spec.md" };
    const old = fuzzing.pick(smith, &fuzzing.spec_paths);
    const new = fuzzing.pick(smith, &targets);
    plan(&e, .{ .from = old, .target = new }) catch |err| switch (err) {
        error.Stopped => return testing.expect(e.status != 0),
        else => |other| return other,
    };
    const after = try fuzzed.applied(arena, &e);
    errdefer {
        std.debug.print("mv '{s}' '{s}'\n", .{ old, new });
        fuzzed.show(before, after);
    }
    try fuzzed.expectKept(arena, before, after, &e);
    const titles_before = try fuzzed.titles(arena, before);
    const titles_after = try fuzzed.titles(arena, after);
    try testing.expectEqual(titles_before.len, titles_after.len);
    for (after.spec_files) |f| try testing.expect(!std.mem.eql(u8, f.path, old));
}

// specrail: see specs/cli/mv.spec.md § 1.1 Move a spec file
test "fuzz: a spec file moved anywhere keeps what names its sections" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const corpus = try fuzzing.seeds(arena_state.allocator(), &.{});
    try testing.fuzz({}, moveAnySpecFile, .{ .corpus = corpus });
}

// ---------------------------------------------------------------- naughty strings

const blns = @import("../testing/blns.zig");

/// A section, and a spec file that names it in a citation in its context
/// and in a dependency entry.
const named_once_each = [_]project.SourceFile{
    .{ .path = "specs/a.spec.md", .content = "# § 1 One\n\nIt MUST work.\n" },
    .{
        .path = "specs/b.spec.md",
        .content = "Context.\nspecrail: see specs/a.spec.md § 1 One\n\n---\n\n# § 1 Two\n\n" ++
            "```toml\ndependencies = [\"specs/a.spec.md § 1 One\"]\n```\n\nIt MUST work.\n",
    },
};

/// Retitling that section to `s` is refused, or, once it is done, whatever
/// named the section names it by its new title.
fn retitleTo(arena: std.mem.Allocator, s: []const u8) !void {
    // Comments that open on a citation and close on a later line too.
    const sources = [_]project.SourceFile{.{
        .path = "src/t.zig",
        .content = "// specrail: verifies specs/a.spec.md § 1 One\n\n" ++
            "/* specrail: verifies specs/b.spec.md § 1 Two */\n\n" ++
            "<!-- specrail: see specs/a.spec.md § 1 One\n-->\n\n" ++
            "(* specrail: see specs/a.spec.md § 1 One\n*)\n",
    }};
    const before: project.Project = .{
        .root = "/nonexistent/specrail-fuzz",
        .config = .{ .spec_root = "specs" },
        .spec_files = &named_once_each,
        .source_files = &sources,
    };
    var e = try Editor.fromProject(try fuzzed.context(arena), "mv", before);
    const target = try std.mem.concat(arena, u8, &.{ "specs/a.spec.md § 1 ", s });
    plan(&e, .{ .from = "specs/a.spec.md § 1 One", .target = target }) catch |err| switch (err) {
        error.Stopped => return testing.expect(e.status != 0),
        else => |other| return other,
    };
    const after = try fuzzed.applied(arena, &e);
    errdefer fuzzed.show(before, after);
    try fuzzed.expectKept(arena, before, after, &e);
    try testing.expectEqual(@as(usize, 1), e.addresses.items.len);
    try fuzzed.expectLanded(arena, after, e.addresses.items[0], .as_written);
}

test "naughty strings: mv retitles a section to any, and what named it follows" {
    var list_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer list_arena.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for (try blns.all(list_arena.allocator())) |s| {
        _ = arena_state.reset(.retain_capacity);
        errdefer std.debug.print("title: \"{f}\"\n", .{std.zig.fmtString(s)});
        try retitleTo(arena_state.allocator(), s);
    }
}

/// The dependency entries, in a basic and a literal string, that name the
/// section `specs/a.spec.md § 1 One` once mv retitles it to `title`.
fn entriesRetitled(arena: std.mem.Allocator, title: []const u8) ![]const u8 {
    const specs = [_]project.SourceFile{ named_once_each[0], .{
        .path = "specs/b.spec.md",
        .content = "# § 1 Two\n\n```toml\ndependencies = [\n" ++
            "  \"specs/a.spec.md § 1 One\",\n  'specs/a.spec.md § 1 One',\n]\n```\n\n" ++
            "It MUST work.\n",
    } };
    const before: project.Project = .{
        .root = "/nonexistent/specrail-fuzz",
        .config = .{ .spec_root = "specs" },
        .spec_files = &specs,
        .source_files = &.{},
    };
    var e = try Editor.fromProject(try fuzzed.context(arena), "mv", before);
    const target = try std.mem.concat(arena, u8, &.{ "specs/a.spec.md § 1 ", title });
    try plan(&e, .{ .from = "specs/a.spec.md § 1 One", .target = target });
    const content = (try fuzzed.applied(arena, &e)).spec_files[1].content;
    const start = std.mem.find(u8, content, "[\n") orelse return error.TestUnexpectedResult;
    const end = std.mem.find(u8, content, "]\n") orelse return error.TestUnexpectedResult;
    return content[start + 2 .. end];
}

test "mv escapes a new title in a dependency entry when its quotes cannot hold it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A literal string holds a backslash as it is; a basic string escapes it.
    try testing.expectEqualStrings(
        "  \"specs/a.spec.md § 1 A\\\\B\",\n  'specs/a.spec.md § 1 A\\B',\n",
        try entriesRetitled(arena, "A\\B"),
    );
    // Neither holds its own quote, and a literal string escapes nothing.
    try testing.expectEqualStrings(
        "  \"specs/a.spec.md § 1 It's \\\"A\\\"\",\n  \"specs/a.spec.md § 1 It's \\\"A\\\"\",\n",
        try entriesRetitled(arena, "It's \"A\""),
    );
}
