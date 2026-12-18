//! `specrail swap`: exchanges two sections, each with its subtree, and
//! rewrites every reference and dependency entry to match.

const std = @import("std");

const cli = @import("../cli.zig");
const edit = @import("edit.zig");

const Editor = edit.Editor;
const Error = edit.Error;

/// Help text for `specrail swap --help`.
pub const usage =
    \\Usage: specrail swap <section> <section>
    \\
    \\Exchange two sections, each with its subsections, so that each takes the
    \\other's place and heading level, and rewrite every reference, citation and
    \\dependency entry that names a section whose number or file changed.
    \\Sections are given in reference form, each quoted as one argument, and may
    \\be in different spec files:
    \\
    \\  specrail swap 'specs/a.spec.md § 2 Title' 'specs/a.spec.md § 3 Other'
    \\
    \\Each section keeps its status: where its new place would give it another,
    \\swap writes the one it had into its metadata block. It keeps its cells the
    \\same way, and a swap that would lose cells changes nothing unless
    \\--drop-platforms is given.
    \\
    \\swap prints the new address of each section, then each file it changed.
    \\
    \\Options:
    \\  --drop-platforms   Swap even if a section loses cells, and take out the keys that name them
    \\  --help             Show this help
    \\
;

/// Plans exchanging the two sections the arguments name.
fn plan(e: *Editor, first_arg: []const u8, second_arg: []const u8) Error!void {
    const a = try e.section(std.mem.trim(u8, first_arg, " \t"));
    const b = try e.section(std.mem.trim(u8, second_arg, " \t"));
    const pa = try e.find(a, "first section");
    const pb = try e.find(b, "second section");
    if (pa.file != pb.file) return swapAcross(e, pa, pb);
    if (pa.index == pb.index) {
        return e.stop(2, "both arguments name § {s} {s}", .{ a.number, a.title });
    }
    if (e.contains(pa, pb) or e.contains(pb, pa)) {
        const msg = "one of § {s} and § {s} lies inside the other; swap exchanges " ++
            "sections where neither is inside the other";
        return e.stop(2, msg, .{ a.number, b.number });
    }
    return swapWithin(e, pa, pb);
}

/// Exchanges two sections in one spec file.
fn swapWithin(e: *Editor, a: edit.Place, b: edit.Place) Error!void {
    const arena = e.ctx.arena;
    var o = try e.outline(a.file);
    const items = o.entries.items;
    const names = [_]edit.Name{ items[a.index].old, items[b.index].old };
    const first = @min(a.index, b.index);
    const second = @max(a.index, b.index);
    const first_end = o.subtreeEnd(first);
    const second_end = o.subtreeEnd(second);
    const first_block = try arena.dupe(edit.Entry, items[first..first_end]);
    const second_block = try arena.dupe(edit.Entry, items[second..second_end]);
    try e.relevel(second_block, items[first].level, .first);
    try e.relevel(first_block, items[second].level, .second);
    const middle = items[first_end..second];
    const swapped = try std.mem.concat(arena, edit.Entry, &.{ second_block, middle, first_block });
    try o.entries.replaceRange(arena, first, second_end - first, swapped);
    return e.finishSections(&.{&o}, &names, .by_position);
}

/// Exchanges two sections in different spec files.
fn swapAcross(e: *Editor, a: edit.Place, b: edit.Place) Error!void {
    const arena = e.ctx.arena;
    var oa = try e.outline(a.file);
    var ob = try e.outline(b.file);
    const a_entry = oa.entries.items[a.index];
    const b_entry = ob.entries.items[b.index];
    const names = [_]edit.Name{ a_entry.old, b_entry.old };
    const a_block = try oa.take(arena, a.index);
    const b_block = try ob.take(arena, b.index);
    try e.relevel(b_block, a_entry.level, .first);
    try e.relevel(a_block, b_entry.level, .first);
    try e.rebaseLinks(a_block, .{ .destination = ob.path, .source = oa.path });
    try e.rebaseLinks(b_block, .{ .destination = oa.path, .source = ob.path });
    try oa.entries.insertSlice(arena, a.index, b_block);
    try ob.entries.insertSlice(arena, b.index, a_block);
    return e.finishSections(&.{ &oa, &ob }, &names, .by_position);
}

/// Runs `specrail swap` and returns its exit status.
pub fn run(ctx: *cli.Ctx, args: []const []const u8) cli.Error!u8 {
    var sections: [2][]const u8 = undefined;
    var n: usize = 0;
    var drop_platforms = false;
    for (args) |a| {
        if (std.mem.eql(u8, a, "--drop-platforms")) {
            drop_platforms = true;
            continue;
        }
        if (std.mem.startsWith(u8, a, "--")) {
            return cli.usageError(ctx, "swap", "unknown option '{s}'", .{a});
        }
        if (n == sections.len) break;
        sections[n] = a;
        n += 1;
    } else if (n == sections.len) {
        var e = (try Editor.open(ctx, "swap")) orelse return 2;
        e.drop_platforms = drop_platforms;
        return e.conclude(plan(&e, sections[0], sections[1]));
    }
    return cli.usageError(ctx, "swap", "swap takes two sections", .{});
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const sandbox = @import("../testing/sandbox.zig");

const fixture = edit.fixture;
const login_path = fixture.login_path;
const authProject = fixture.authProject;
const expectChecks = fixture.expectChecks;
const expectUnchanged = fixture.expectUnchanged;

fn runSwap(s: *sandbox.Sandbox, a: []const u8, b: []const u8) !sandbox.Sandbox.Output {
    return s.runAtRoot(&.{ "swap", a, b });
}

// specrail: verifies specs/format/links.spec.md § 6.5.3 swap
test "swap rewrites the section links that name a section it renumbers, and nothing else" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    try s.write("specs/a.spec.md",
        \\# § 1 One
        \\
        \\A Bee MUST  buzz, as [specs/b.spec.md § 2 Bee](b.spec.md#-2-bee) says.
        \\It MUST NOT sting: [specs/b.spec.md § 1.1 Sting](b.spec.md#-11-sting).
        \\It MUST fly, as [specs/b.spec.md § 3 Fly](b.spec.md#-3-fly) says.
        \\
    );
    try s.write("specs/b.spec.md",
        \\# § 1 Wasp
        \\
        \\## § 1.1 Sting
        \\
        \\It MUST sting, unlike a Bee, [§ 2 Bee](#-2-bee).
        \\
        \\# § 2 Bee
        \\
        \\A Bee MUST buzz.
        \\
        \\# § 3 Fly
        \\
        \\It MUST fly.
        \\
    );
    const o = try runSwap(&s, "specs/b.spec.md § 1 Wasp", "specs/b.spec.md § 2 Bee");
    try testing.expectEqual(@as(u8, 0), o.code);
    // Wasp is § 2 now, so Sting, which is in it, is § 2.1. Fly is still § 3.
    try testing.expectEqualStrings(
        \\# § 1 One
        \\
        \\A Bee MUST  buzz, as [specs/b.spec.md § 1 Bee](b.spec.md#-1-bee) says.
        \\It MUST NOT sting: [specs/b.spec.md § 2.1 Sting](b.spec.md#-21-sting).
        \\It MUST fly, as [specs/b.spec.md § 3 Fly](b.spec.md#-3-fly) says.
        \\
    , try s.read("specs/a.spec.md"));
    try testing.expectEqualStrings(
        \\# § 1 Bee
        \\
        \\A Bee MUST buzz.
        \\
        \\# § 2 Wasp
        \\
        \\## § 2.1 Sting
        \\
        \\It MUST sting, unlike a Bee, [§ 1 Bee](#-1-bee).
        \\
        \\# § 3 Fly
        \\
        \\It MUST fly.
        \\
    , try s.read("specs/b.spec.md"));
}

// specrail: verifies specs/format/links.spec.md § 6.8 Targets kept
test "a target that was right before swap changes another section's anchor is right after" {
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
    const o = try runSwap(&s, "specs/b.spec.md § 1.1 Notes", "specs/b.spec.md § 1.2 Other");
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings(
        \\# § 1 See
        \\
        \\It MUST see [specs/b.spec.md § 11 Notes](b.spec.md#-11-notes).
        \\It MUST read [specs/b.spec.md](b.spec.md).
        \\
    , try s.read("specs/c.spec.md"));
}

// specrail: verifies specs/cli/swap.spec.md § 1.1 Exchange
test "swap exchanges two sections with their subtrees, and what names them follows" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    // § 1 Login has § 1.1 Password and § 1.2 Google below it; § 2 Logout is a leaf.
    const o = try runSwap(&s, login_path ++ " § 1 Login", login_path ++ " § 2 Logout");
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings(
        \\# § 1 Logout
        \\
        \\It MUST log out.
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
    , try s.read(login_path));
    const dependency = "\"specs/auth/login.spec.md § 2.2 Google\"";
    try sandbox.expectContains(try s.read("specs/other.spec.md"), dependency);
    try testing.expectEqualStrings(
        \\// specrail: verifies specs/auth/login.spec.md § 2.1 Password
        \\// specrail: verifies specs/auth/login.spec.md § 2.2 Google
        \\// specrail: verifies specs/auth/login.spec.md § 1 Logout
        \\// specrail: verifies specs/other.spec.md § 1 Waits
        \\
    , try s.read("src/t.zig"));
    try expectChecks(&s);
}

// specrail: verifies specs/cli/swap.spec.md § 1.1 Exchange
test "swap numbers its file by position, and what names any section that changes follows" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    // Third and what is in it are not swapped, but are numbered out of order.
    try s.write("specs/a.spec.md",
        \\# § 1 First
        \\
        \\It MUST be first.
        \\
        \\# § 4 Second
        \\
        \\It MUST be second.
        \\
        \\# § 7 Third
        \\
        \\## § 7.5 Inner
        \\
        \\It MUST be inner.
        \\
    );
    try s.write("specs/b.spec.md",
        \\# § 1 Waits
        \\```toml
        \\dependencies = [
        \\  "specs/a.spec.md § 1 First",
        \\  "specs/a.spec.md § 7 Third",
        \\]
        \\```
        \\It MUST wait.
        \\
    );
    try s.write("src/t.zig",
        \\// specrail: verifies specs/a.spec.md § 4 Second
        \\// specrail: verifies specs/a.spec.md § 7.5 Inner
        \\
    );
    const o = try runSwap(&s, "specs/a.spec.md § 1 First", "specs/a.spec.md § 4 Second");
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings(
        \\# § 1 Second
        \\
        \\It MUST be second.
        \\
        \\# § 2 First
        \\
        \\It MUST be first.
        \\
        \\# § 3 Third
        \\
        \\## § 3.1 Inner
        \\
        \\It MUST be inner.
        \\
    , try s.read("specs/a.spec.md"));
    try testing.expectEqualStrings(
        \\# § 1 Waits
        \\```toml
        \\dependencies = [
        \\  "specs/a.spec.md § 2 First",
        \\  "specs/a.spec.md § 3 Third",
        \\]
        \\```
        \\It MUST wait.
        \\
    , try s.read("specs/b.spec.md"));
    try testing.expectEqualStrings(
        \\// specrail: verifies specs/a.spec.md § 1 Second
        \\// specrail: verifies specs/a.spec.md § 3.1 Inner
        \\
    , try s.read("src/t.zig"));
}

// specrail: verifies specs/cli/swap.spec.md § 1.1 Exchange
test "swap rewrites citations as it rewrites references" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const cites = "// specrail: see specs/auth/login.spec.md § 2 Logout\n" ++
        "// specrail: see specs/auth/login.spec.md § 1 Login\n";
    try s.write("src/cite.zig", cites);
    const o = try runSwap(&s, login_path ++ " § 1 Login", "see " ++ login_path ++ " § 2 Logout");
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings(
        "// specrail: see specs/auth/login.spec.md § 1 Logout\n" ++
            "// specrail: see specs/auth/login.spec.md § 2 Login\n",
        try s.read("src/cite.zig"),
    );
    try expectChecks(&s);
}

// specrail: verifies specs/cli/swap.spec.md § 1.1 Exchange
test "swapped sections take each other's heading level" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const o = try runSwap(&s, login_path ++ " § 2 Logout", login_path ++ " § 1.1 Password");
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings(
        \\# § 1 Login
        \\
        \\## § 1.1 Logout
        \\
        \\It MUST log out.
        \\
        \\## § 1.2 Google
        \\
        \\It MUST accept Google.
        \\
        \\# § 2 Password
        \\
        \\It MUST accept a password.
        \\
    , try s.read(login_path));
    try expectChecks(&s);
}

// specrail: verifies specs/cli/swap.spec.md § 1.2 Across files
test "swap exchanges sections in different spec files" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const o = try runSwap(&s, login_path ++ " § 2 Logout", "specs/other.spec.md § 1 Waits");
    try testing.expectEqual(@as(u8, 0), o.code);
    const other = "# § 1 Logout\n\nIt MUST log out.\n";
    try testing.expectEqualStrings(other, try s.read("specs/other.spec.md"));
    try sandbox.expectContains(try s.read(login_path),
        \\# § 2 Waits
        \\```toml
        \\dependencies = ["specs/auth/login.spec.md § 1.2 Google"]
        \\```
        \\It MUST wait.
        \\
    );
    const t = try s.read("src/t.zig");
    try sandbox.expectContains(t, "// specrail: verifies specs/other.spec.md § 1 Logout\n");
    try sandbox.expectContains(t, "// specrail: verifies specs/auth/login.spec.md § 2 Waits\n");
    try expectChecks(&s);
}

// specrail: verifies specs/format/links.spec.md § 6.11 Swaps across files
test "sections swapped between files take their links' paths along, and theirs" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.linking();
    const o = try runSwap(&s, "specs/a.spec.md § 2 Two", "specs/b.spec.md § 2 Bee");
    try testing.expectEqual(@as(u8, 0), o.code);
    const a = try s.read("specs/a.spec.md");
    const b = try s.read("specs/b.spec.md");
    // Two's link to the file it left gains the path, and Bee's link to Two
    // names it where it went.
    try sandbox.expectContains(b, "unlike [specs/a.spec.md § 1 One](a.spec.md#-1-one).");
    try sandbox.expectContains(a, "after [specs/b.spec.md § 2 Two](b.spec.md#-2-two).");
    // One's links, which stays, trade the path between them.
    try sandbox.expectContains(a, "as [specs/b.spec.md § 2 Two](b.spec.md#-2-two) and " ++
        "[§ 2 Bee](#-2-bee) say.");
    try expectChecks(&s);
}

// specrail: verifies specs/format/links.spec.md § 9.8.3 swap
test "swap rewrites the links in reasons that name the sections it exchanges" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.reasoning();
    const o = try runSwap(&s, "specs/b.spec.md § 1 Wasp", "specs/b.spec.md § 2 Bee");
    try testing.expectEqual(@as(u8, 0), o.code);
    const bee = "\"[§ 2 Two] and [specs/b.spec.md § 1 Bee] cover it, as [specs/b.spec.md] says\"";
    try sandbox.expectContains(try s.read("specs/a.spec.md"), bee);
    try expectChecks(&s);
}

// specrail: verifies specs/format/links.spec.md § 9.9 Reasons across files
test "sections swapped between files take the paths of the links in their reasons along" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try s.reasoning();
    const o = try runSwap(&s, "specs/a.spec.md § 2 Two", "specs/b.spec.md § 2 Bee");
    try testing.expectEqual(@as(u8, 0), o.code);
    const a = try s.read("specs/a.spec.md");
    const b = try s.read("specs/b.spec.md");
    try sandbox.expectContains(a, "\"[specs/b.spec.md § 2 Two] and [§ 2 Bee] cover it");
    try sandbox.expectContains(a, "unjudged = 'after [specs/b.spec.md § 2 Two]'");
    try sandbox.expectContains(b, "unjudged = \"unlike [specs/a.spec.md § 1 One]\"");
    try expectChecks(&s);
}

// specrail: verifies specs/cli/swap.spec.md § 1.5 Status kept
test "swapped sections keep their statuses, written as their own where they differ" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    try s.write(fixture.later_path, fixture.later);
    const o = try runSwap(&s, login_path ++ " § 2 Logout", fixture.later_path ++ " § 1.1 Soon");
    try testing.expectEqual(@as(u8, 0), o.code);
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

// specrail: verifies specs/cli/swap.spec.md § 1.6 Cells kept
test "swapped sections keep their cells, and a section without a scope gains its new one" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try fixture.clientsProject(&s);
    const path = fixture.clients_path;
    const o = try runSwap(&s, path ++ " § 1.1 Tray", path ++ " § 3.1 Health");
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings(
        "specrail: specs/clients.spec.md § 1.1 Health gains cells on ios, windows\n",
        o.stderr,
    );
    try sandbox.expectContains(try s.read(path),
        \\## § 3.1 Tray
        \\```toml
        \\platforms        = ["clients"]
        \\excluded_android = "Not on Android"
        \\status_windows   = "planned"
        \\```
        \\
        \\It MUST sit in the tray.
        \\
    );
    const refused = try runSwap(&s, path ++ " § 3.1 Tray", path ++ " § 2.1 Push");
    try testing.expectEqual(@as(u8, 2), refused.code);
    try sandbox.expectContains(refused.stderr, "would lose its cells on windows");
}

// specrail: verifies specs/cli/swap.spec.md § 1.6 Cells kept
test "--drop-platforms lets a swap lose cells, and swap says which" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try fixture.clientsProject(&s);
    const tray = fixture.clients_path ++ " § 1.1 Tray";
    const push = fixture.clients_path ++ " § 2.1 Push";
    const refused = try runSwap(&s, tray, push);
    try testing.expectEqual(@as(u8, 2), refused.code);
    try sandbox.expectContains(refused.stderr, "Give --drop-platforms");
    const o = try s.runAtRoot(&.{ "swap", "--drop-platforms", tray, push });
    try testing.expectEqual(@as(u8, 0), o.code);
    try sandbox.expectContains(o.stderr, "Tray drops its cells on windows");
    try sandbox.expectContains(o.stderr, "Push drops its cells on android");
}

// specrail: verifies specs/cli/swap.spec.md § 2.5 Report
test "swap prints the new addresses, the first argument's first, then the files it modified" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    // Login, the first argument, ends up after Logout, and is still listed first.
    const o = try runSwap(&s, login_path ++ " § 1 Login", login_path ++ " § 2 Logout");
    try testing.expectEqual(@as(u8, 0), o.code);
    try testing.expectEqualStrings(
        \\specs/auth/login.spec.md § 2 Login
        \\specs/auth/login.spec.md § 1 Logout
        \\specs/auth/login.spec.md
        \\specs/other.spec.md
        \\src/t.zig
        \\
    , o.stdout);
    try testing.expectEqualStrings("", o.stderr);
    // An error goes to stderr, and nothing to stdout.
    const stale = try runSwap(&s, login_path ++ " § 2 Logn", login_path ++ " § 1 Logout");
    try testing.expectEqual(@as(u8, 1), stale.code);
    try testing.expectEqualStrings("", stale.stdout);
    try sandbox.expectContains(stale.stderr, "stale first section § 2 Logn");
}

// specrail: verifies specs/cli/swap.spec.md § 1.3 Sections must match
test "a stale or dangling section changes nothing" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const logout = login_path ++ " § 2 Logout";
    const stale = try runSwap(&s, login_path ++ " § 1 Logn", logout);
    try testing.expectEqual(@as(u8, 1), stale.code);
    try sandbox.expectContains(stale.stderr, "stale first section § 1 Logn");
    try testing.expectEqualStrings("", stale.stdout);
    const dangling = try runSwap(&s, logout, login_path ++ " § 7 Nope");
    try testing.expectEqual(@as(u8, 1), dangling.code);
    try sandbox.expectContains(dangling.stderr, "dangling second section");
    // § 1.2 Google is not top-level, so not the § 3 it meant.
    const elsewhere = try runSwap(&s, login_path ++ " § 3 Google", logout);
    try testing.expectEqual(@as(u8, 1), elsewhere.code);
    try sandbox.expectContains(elsewhere.stderr, "dangling first section: " ++ login_path ++
        " has no § 3 and no top-level section titled 'Google'");
    try expectUnchanged(&s);
}

// specrail: verifies specs/cli/swap.spec.md § 1.4 Nested sections
test "swap refuses a section and itself, or a section and one inside it" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const top = login_path ++ " § 1 Login";
    try testing.expectEqual(@as(u8, 2), (try runSwap(&s, top, top)).code);
    const nested = try runSwap(&s, login_path ++ " § 1.2 Google", top);
    try testing.expectEqual(@as(u8, 2), nested.code);
    try sandbox.expectContains(nested.stderr, "lies inside the other");
    try expectUnchanged(&s);
}

// specrail: verifies specs/cli/swap.spec.md § 2.6 Sections kept
test "a --- swapped into a file without a separator stops swap" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const ruled = "Context.\n\n---\n\n# § 1 One\n\nIt MUST work.\n\n---\n\nMore.\n";
    try s.write("specs/ruled.spec.md", ruled);
    const o = try runSwap(&s, "specs/ruled.spec.md § 1 One", login_path ++ " § 2 Logout");
    try testing.expectEqual(@as(u8, 2), o.code);
    try sandbox.expectContains(o.stderr, "would become its separator");
    try testing.expectEqualStrings(ruled, try s.read("specs/ruled.spec.md"));
    try expectUnchanged(&s);
}

// specrail: verifies specs/cli/swap.spec.md § 2.3 Unparseable files
test "a spec file that ends inside an unclosed code block is not rewritten" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const open = "# § 1 Open\n\n```zig\nconst a = 1;\n";
    try s.write("specs/open.spec.md", open);
    const o = try runSwap(&s, "specs/open.spec.md § 1 Open", login_path ++ " § 2 Logout");
    try testing.expectEqual(@as(u8, 1), o.code);
    try sandbox.expectContains(o.stderr, "this code block is never closed");
    try testing.expectEqualStrings(open, try s.read("specs/open.spec.md"));
    try expectUnchanged(&s);
}

// specrail: verifies specs/cli/swap.spec.md § 1.4 Nested sections
test "a section is inside another by its heading level, whatever its number" {
    // Found by fuzzing: in a file numbered out of order, swap compared
    // numbers, took two nested sections for separate ones, and crashed.
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const odd = "# § 1.2 One\n\nIt MUST work.\n\n## § 1.1.1 Two\n\nIt MUST work.\n";
    try s.write("specs/odd.spec.md", odd);
    const o = try runSwap(&s, "specs/odd.spec.md § 1.2 One", "specs/odd.spec.md § 1.1.1 Two");
    try testing.expectEqual(@as(u8, 2), o.code);
    try sandbox.expectContains(o.stderr, "lies inside the other");
    try testing.expectEqualStrings(odd, try s.read("specs/odd.spec.md"));
}

// specrail: verifies specs/cli/swap.spec.md § 2.1 Below the spec root
test "swap refuses paths, and sections outside the spec root" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const logout = login_path ++ " § 2 Logout";
    const refused = [_][]const u8{
        "../outside.spec.md § 1 X",
        "/outside.spec.md § 1 X",
        "src/t.spec.md § 1 X",
        "specs/other.spec.md",
    };
    for (refused) |arg| {
        const o = try runSwap(&s, logout, arg);
        try testing.expectEqual(@as(u8, 2), o.code);
        try testing.expectEqualStrings("", o.stdout);
    }
    try expectUnchanged(&s);
}

// specrail: verifies specs/cli/swap.spec.md § 2.2 Symbolic links
test "swap refuses to write through a symbolic link" {
    var outside = try sandbox.Sandbox.init();
    defer outside.deinit();
    const reference = "// specrail: verifies specs/auth/login.spec.md § 2 Logout\n";
    try outside.write("linked.zig", reference);
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const target = try std.Io.Dir.path.join(testing.allocator, &.{ outside.root, "linked.zig" });
    defer testing.allocator.free(target);
    try s.symlink(target, "src/linked.zig");
    const o = try runSwap(&s, login_path ++ " § 1 Login", login_path ++ " § 2 Logout");
    try testing.expectEqual(@as(u8, 2), o.code);
    try sandbox.expectContains(o.stderr, "src/linked.zig is a symbolic link");
    try testing.expectEqualStrings(reference, try outside.read("linked.zig"));
    try expectUnchanged(&s);
}

// specrail: verifies specs/cli/swap.spec.md § 2.3 Unparseable files
test "swap refuses to rewrite a spec file with two sections of one number and title" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const twice = "# § 1 Twice\n\nIt MUST be one.\n\n# § 1 Twice\n\nIt MUST be the other.\n\n" ++
        "# § 2 Once\n\nIt MUST be.\n";
    try s.write("specs/twice.spec.md", twice);
    const o = try runSwap(&s, login_path ++ " § 2 Logout", "specs/twice.spec.md § 2 Once");
    try testing.expectEqual(@as(u8, 1), o.code);
    try sandbox.expectContains(o.stderr, "specrail: specs/twice.spec.md has errors that keep " ++
        "swap from rewriting it:\n");
    try sandbox.expectContains(o.stderr, "specs/twice.spec.md:5:1: error: duplicate section § 1 " ++
        "Twice");
    try testing.expectEqualStrings(twice, try s.read("specs/twice.spec.md"));
    try expectUnchanged(&s);
}

// specrail: verifies specs/cli/swap.spec.md § 2.3 Unparseable files
test "swap refuses to rewrite a spec file whose section tree is broken" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    const broken = "## § 1 Deep\n\nIt MUST be deep.\n";
    try s.write("specs/broken.spec.md", broken);
    const o = try runSwap(&s, login_path ++ " § 2 Logout", "specs/broken.spec.md § 1 Deep");
    try testing.expectEqual(@as(u8, 1), o.code);
    try sandbox.expectContains(o.stderr, "must be level 1");
    try testing.expectEqualStrings(broken, try s.read("specs/broken.spec.md"));
    try expectUnchanged(&s);
}

// specrail: verifies specs/cli/swap.spec.md § 2.4 Failed writes
test "when a file cannot be written, swap changes nothing and cleans up" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    try authProject(&s);
    // Across files, swap writes the spec file of the first section, then the
    // other's, then src/t.zig. Something already at the second temporary
    // path makes that write fail after the first is staged.
    try s.write("specs/.other.spec.md.1.specrail-tmp/blocker", "");
    const o = try runSwap(&s, login_path ++ " § 2 Logout", "specs/other.spec.md § 1 Waits");
    try testing.expectEqual(@as(u8, 2), o.code);
    try sandbox.expectContains(o.stderr, "nothing was changed");
    try expectUnchanged(&s);
    const other = try s.read("specs/other.spec.md");
    try sandbox.expectContains(other, "# § 1 Waits\n");
    try testing.expect(!s.exists("specs/auth/.login.spec.md.0.specrail-tmp"));
}

// specrail: verifies specs/cli/swap.spec.md § 2.4 Failed writes
test "whichever file cannot be written, swap has replaced no other yet" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try s.write("specrail.toml", "spec_root = \"specs\"\n");
    const before = [_][2][]const u8{
        .{ "specs/a.spec.md", "# § 1 One\n\nIt MUST be one.\n\n# § 2 Two\n\nIt MUST be two.\n" },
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
    for (temporaries, before) |temporary, unwritable| {
        try s.write(try arena.print("{s}/blocker", .{temporary}), "");
        const o = try runSwap(&s, "specs/a.spec.md § 1 One", "specs/a.spec.md § 2 Two");
        try testing.expectEqual(@as(u8, 2), o.code);
        const says = try arena.print("cannot write {s}", .{unwritable[0]});
        try sandbox.expectContains(o.stderr, says);
        // All three are as they were, so none was replaced before the failure.
        for (before) |file| try testing.expectEqualStrings(file[1], try s.read(file[0]));
        try s.tmp.dir.deleteTree(testing.io, temporary);
    }
    // With nothing in the way, the same swap replaces all three.
    const done = try runSwap(&s, "specs/a.spec.md § 1 One", "specs/a.spec.md § 2 Two");
    try testing.expectEqual(@as(u8, 0), done.code);
    for (before) |file| {
        try testing.expect(!std.mem.eql(u8, file[1], try s.read(file[0])));
    }
}

// ---------------------------------------------------------------- fuzz tests

const fuzzing = @import("../testing/fuzzing.zig");
const fuzzed = edit.fuzzed;

/// Swapping any two sections keeps every reference and dependency entry that
/// named a section exactly, keeps every title and line of prose, and puts
/// each section where swap says; swapping them back restores every heading.
fn swapAndBack(_: void, smith: *testing.Smith) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before = try fuzzed.madeUp(smith, arena);
    var e = try Editor.fromProject(try fuzzed.context(arena), "swap", before);
    const a = (try fuzzed.pickSection(smith, arena, &e)) orelse return;
    const b = (try fuzzed.pickSection(smith, arena, &e)) orelse return;
    plan(&e, a, b) catch |err| switch (err) {
        // A refusal changes nothing; it only has to say so.
        error.Stopped => return testing.expect(e.status != 0),
        else => |other| return other,
    };
    const once = try fuzzed.applied(arena, &e);
    errdefer {
        std.debug.print("swap '{s}' '{s}'\n", .{ a, b });
        fuzzed.show(before, once);
    }
    try fuzzed.expectKept(arena, before, once, &e);
    try testing.expectEqual(@as(usize, 2), e.addresses.items.len);
    for (e.addresses.items) |address| try fuzzed.expectLanded(arena, once, address, .by_position);
    const titles_before = try fuzzed.titles(arena, before);
    const titles_once = try fuzzed.titles(arena, once);
    try testing.expectEqual(titles_before.len, titles_once.len);
    for (titles_before, titles_once) |x, y| try testing.expectEqualStrings(x, y);
    // Every section keeps its effective status, both ways.
    const statuses_before = try fuzzed.statuses(arena, before);
    try fuzzed.expectStatuses(arena, statuses_before, once);
    const cells_before = try fuzzed.cells(arena, before, .titled);
    try fuzzed.expectCellsKept(cells_before, try fuzzed.cells(arena, once, .titled));
    // Swapping the two back, at the addresses swap gave, restores every
    // heading's file, level and title, in order.
    var back = try Editor.fromProject(try fuzzed.context(arena), "swap", once);
    // A section that the first swap gave cells, under a scope it did not
    // have, loses them going back, which swap refuses without
    // --drop-platforms.
    for (e.notes.items) |n| {
        if (std.mem.find(u8, n, " gains cells on ") != null) back.drop_platforms = true;
    }
    plan(&back, e.addresses.items[0], e.addresses.items[1]) catch |err| switch (err) {
        // A spec file swap cannot rewrite may name, by chance, a section the
        // first swap renamed; swapping back would rename it again, so swap
        // refuses, with status 1. Anything else that stops it is a bug.
        error.Stopped => return testing.expectEqual(@as(u8, 1), back.status),
        else => |other| return other,
    };
    const twice = try fuzzed.applied(arena, &back);
    try fuzzed.expectKept(arena, once, twice, &back);
    try fuzzed.expectStatuses(arena, statuses_before, twice);
    const outline_before = try fuzzed.outlineOf(arena, before);
    try testing.expectEqualStrings(outline_before, try fuzzed.outlineOf(arena, twice));
}

// specrail: see specs/cli/swap.spec.md § 1.1 Exchange
// specrail: see specs/cli/swap.spec.md § 1.2 Across files
// specrail: see specs/cli/swap.spec.md § 1.5 Status kept
// specrail: see specs/cli/swap.spec.md § 1.6 Cells kept
// specrail: see specs/cli/swap.spec.md § 2.5 Report
test "fuzz: two sections swapped keep what names them, and swap back" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const corpus = try fuzzing.seeds(arena_state.allocator(), &.{
        // Found by fuzzing: swapped, each section gains cells, which
        // swapping them back would lose.
        @embedFile("../testing/seeds/swap-back-gains-cells"),
    });
    try testing.fuzz({}, swapAndBack, .{ .corpus = corpus });
}
