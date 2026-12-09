//! `specrail judge`: asks a model whether the tests that verify a leaf prove
//! it. What it asks about are its subjects: built work that check already
//! counts as covered.

const std = @import("std");
const Allocator = std.mem.Allocator;

const check = @import("check.zig");
const context = @import("context.zig");
const platforms = @import("platforms.zig");
const project = @import("project.zig");
const refs = @import("refs.zig");

/// What the judge asks about: a done leaf without a scope that a reference
/// names, or a done cell that a reference covers, since a test on one
/// platform proves a requirement only there.
pub const Subject = struct {
    /// The index of the leaf's spec file among the analysis's spec files.
    file: usize,
    /// The index of the leaf among its file's sections.
    section: usize,
    /// For a cell, the index of its platform among the declared entries;
    /// null for a leaf without a scope.
    platform: ?usize = null,
};

/// The subjects of the project `an` analyzed, by file, then section, then
/// platform.
pub fn subjects(arena: Allocator, an: check.Analysis) Allocator.Error![]const Subject {
    var out: std.ArrayList(Subject) = .empty;
    errdefer out.deinit(arena);
    for (an.specs, an.scopes, 0..) |*sf, scopes, fi| {
        sections: for (sf.sections, scopes, 0..) |s, scope, si| {
            if (!s.is_leaf) continue :sections;
            const cells = scope orelse {
                if (s.effective == .done and s.references > 0) {
                    try out.append(arena, .{ .file = fi, .section = si });
                }
                continue :sections;
            };
            var it = cells.iterator(.{});
            while (it.next()) |p| {
                const done = platforms.cellStatus(sf, si, an.platforms[p].name) == .done;
                if (done and s.cell_references[p] > 0) {
                    try out.append(arena, .{ .file = fi, .section = si, .platform = p });
                }
            }
        }
    }
    return out.toOwnedSlice(arena);
}

/// The lines of a test, as the judge is shown them.
pub const Test = struct {
    /// The test's file.
    path: []const u8,
    /// The 1-based line of the test's first line.
    first: u32,
    /// Its lines, without line endings, and without citations.
    lines: []const []const u8,
};

/// The lines of the test that the reference group whose last line is the
/// 1-based line `last` of `content` labels; no lines when nothing follows
/// the group.
pub fn testLines(
    arena: Allocator,
    path: []const u8,
    content: []const u8,
    last: u32,
) Allocator.Error!Test {
    var all: std.ArrayList([]const u8) = .empty;
    defer all.deinit(arena);
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |raw| {
        if (it.index == null and raw.len == 0) break;
        try all.append(arena, std.mem.trimEnd(u8, raw, "\r"));
    }
    const lines = all.items;
    var first: usize = last;
    while (first < lines.len and isBlank(lines[first])) first += 1;
    if (first == lines.len) return .{ .path = path, .first = last + 1, .lines = &.{} };
    const end = testEnd(lines, first);
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(arena);
    for (lines[first..end]) |l| {
        if (refs.scanLine(l) == null) try out.append(arena, l);
    }
    return .{ .path = path, .first = @intCast(first + 1), .lines = try out.toOwnedSlice(arena) };
}

/// The index of the line after the last line of the test whose first line
/// is `lines[first]`, its trailing blank lines left out.
fn testEnd(lines: []const []const u8, first: usize) usize {
    const base = indentation(lines[first]);
    var deeper = false;
    var end = first + 1;
    var i = first + 1;
    while (i < lines.len) : (i += 1) {
        const l = lines[i];
        if (refs.scanLine(l)) |found| {
            if (found.kind == .reference) break;
        }
        if (isBlank(l)) {
            const next_starts = i + 1 < lines.len and !isBlank(lines[i + 1]) and
                indentation(lines[i + 1]) <= base;
            if (next_starts and !deeper) break;
            continue;
        }
        const depth = indentation(l);
        if (depth < base) break;
        if (depth == base and deeper) {
            if (closes(l)) end = i + 1;
            break;
        }
        if (depth > base) deeper = true;
        end = i + 1;
    }
    return end;
}

/// Whether `line` holds nothing but spaces and tabs.
fn isBlank(line: []const u8) bool {
    return std.mem.trim(u8, line, " \t").len == 0;
}

/// The number of spaces and tabs before the first other character of
/// `line`, each counting as one.
fn indentation(line: []const u8) usize {
    return std.mem.findNone(u8, line, " \t") orelse line.len;
}

/// Whether `line` closes a block: it starts with `}`, `)` or `]`, or with
/// the word `end`.
fn closes(line: []const u8) bool {
    const t = line[indentation(line)..];
    if (t.len == 0) return false;
    if (t[0] == '}' or t[0] == ')' or t[0] == ']') return true;
    if (!std.mem.startsWith(u8, t, "end")) return false;
    return t.len == 3 or !(std.ascii.isAlphanumeric(t[3]) or t[3] == '_');
}

/// What the judge is shown about a subject.
pub const Material = struct {
    /// The context of the leaf's ancestor files and of its own file, its
    /// ancestor sections and the leaf, as `specrail context` prints them.
    context: []const u8,
    /// The tests whose reference groups name the leaf, or for a cell cover
    /// it, in order of path and line.
    tests: []const Test,
};

/// What the judge is shown about `subject` of the project `an` analyzed,
/// whose spec root is `spec_root` and whose scanned files are `sources`.
pub fn material(
    arena: Allocator,
    an: check.Analysis,
    spec_root: []const u8,
    sources: []const project.SourceFile,
    subject: Subject,
) Allocator.Error!Material {
    const sf = &an.specs[subject.file];
    const leaf = sf.sections[subject.section];
    var groups: std.ArrayList(usize) = .empty;
    defer groups.deinit(arena);
    for (an.references) |r| {
        const names = std.mem.eql(u8, r.form.path, sf.path) and
            std.mem.eql(u8, r.form.number, leaf.number) and
            std.mem.eql(u8, r.form.title, leaf.title);
        if (!names) continue;
        if (subject.platform) |p| {
            const covers = r.covers orelse continue;
            if (!covers.isSet(p)) continue;
        }
        if (std.mem.findScalar(usize, groups.items, r.group) == null) {
            try groups.append(arena, r.group);
        }
    }
    std.mem.sort(usize, groups.items, an.groups, byLocation);
    var tests: std.ArrayList(Test) = .empty;
    errdefer tests.deinit(arena);
    found: for (groups.items) |gi| {
        const g = an.groups[gi];
        const content = for (sources) |f| {
            if (std.mem.eql(u8, f.path, g.path)) break f.content;
        } else continue :found;
        const t = try testLines(arena, g.path, content, g.line + g.size - 1);
        if (t.lines.len > 0) try tests.append(arena, t);
    }
    return .{
        .context = try context.reading(arena, an, spec_root, sf, subject.section),
        .tests = try tests.toOwnedSlice(arena),
    };
}

/// Whether reference group `a` comes before `b`, by path and then line.
fn byLocation(groups: []const check.Group, a: usize, b: usize) bool { // order: reads as a < b
    return switch (std.mem.order(u8, groups[a].path, groups[b].path)) {
        .lt => true,
        .gt => false,
        .eq => groups[a].line < groups[b].line,
    };
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const config = @import("config.zig");

/// A test's first line and its lines joined with `\n`, as a test expects
/// them.
const Lines = struct { first: u32, lines: []const u8 };

/// Fails unless the test below the reference group that ends on line `last`
/// of `content` is `want`.
fn expectTest(content: []const u8, last: u32, want: Lines) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const got = try testLines(arena, "t", content, last);
    const joined = try std.mem.join(arena, "\n", got.lines);
    try testing.expectEqualStrings(want.lines, joined);
    try testing.expectEqual(want.first, got.first);
}

// specrail: verifies specs/cli/judge.spec.md § 3.1 A test's first line
// specrail: verifies specs/cli/judge.spec.md § 3.2 A test's last line
test "a test runs from below its reference group until its indentation comes back" {
    // Braces: the closing line ends the test, and is part of it.
    try expectTest(
        \\// specrail: verifies specs/a.spec.md § 1 One
        \\
        \\test "one" {
        \\    try run();
        \\
        \\    try check();
        \\}
        \\
        \\test "two" {}
    , 1, .{ .first = 3, .lines = "test \"one\" {\n    try run();\n\n    try check();\n}" });
    // Indentation: the next definition ends the test, and is not part of it.
    try expectTest(
        \\# specrail: verifies specs/a.spec.md § 1 One
        \\def test_one():
        \\    assert run()
        \\
        \\def test_two():
    , 1, .{ .first = 2, .lines = "def test_one():\n    assert run()" });
    // A closing `end` is part of the test; an outer one is not.
    try expectTest(
        \\describe "login" do
        \\  # specrail: verifies specs/a.spec.md § 1 One
        \\  # specrail: verifies specs/a.spec.md § 2 Two
        \\  it "logs in" do
        \\    expect(login).to be true
        \\  end
        \\end
    , 3, .{ .first = 4, .lines = "  it \"logs in\" do\n    expect(login).to be true\n  end" });
    // A line indented less ends it; so does another reference group.
    try expectTest(
        \\  // specrail: verifies specs/a.spec.md § 1 One
        \\  check(1)
        \\  check(2)
        \\done()
    , 1, .{ .first = 2, .lines = "  check(1)\n  check(2)" });
    try expectTest(
        \\// specrail: verifies specs/a.spec.md § 1 One
        \\check(1)
        \\// specrail: verifies specs/a.spec.md § 2 Two
        \\check(2)
    , 1, .{ .first = 2, .lines = "check(1)" });
    // A blank line before more at the same depth ends a test with no body.
    try expectTest(
        \\# specrail: verifies specs/a.spec.md § 1 One
        \\assert run()
        \\
        \\assert other()
    , 1, .{ .first = 2, .lines = "assert run()" });
    // Until the end of the file, without the blank lines there.
    try expectTest(
        \\// specrail: verifies specs/a.spec.md § 1 One
        \\test "one" {
        \\    try run();
        \\
        \\
    , 1, .{ .first = 2, .lines = "test \"one\" {\n    try run();" });
    // Nothing follows the group.
    const alone = "// specrail: verifies specs/a.spec.md § 1 One\n\n";
    try expectTest(alone, 1, .{ .first = 2, .lines = "" });
}

// specrail: verifies specs/cli/judge.spec.md § 3.3 Indentation
test "a tab indents as far as a space" {
    try expectTest(
        "// specrail: verifies specs/a.spec.md § 1 One\n" ++
            "\tcheck(1)\n" ++
            " check(2)\n" ++
            "done()\n",
        1,
        .{ .first = 2, .lines = "\tcheck(1)\n check(2)" },
    );
    // `endpoint` is not the word `end`.
    try expectTest(
        \\# specrail: verifies specs/a.spec.md § 1 One
        \\it "works" do
        \\  check
        \\endpoint
    , 1, .{ .first = 2, .lines = "it \"works\" do\n  check" });
}

/// A test as a test expects it: its path, its first line, and its lines
/// joined with `\n`.
const WantedTest = struct { []const u8, u32, []const u8 };

/// Fails unless `got` are the tests `want`.
fn expectTests(got: []const Test, want: []const WantedTest) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        const path, const first, const lines = w;
        try testing.expectEqualStrings(path, g.path);
        try testing.expectEqual(first, g.first);
        const joined = try std.mem.join(testing.allocator, "\n", g.lines);
        defer testing.allocator.free(joined);
        try testing.expectEqualStrings(lines, joined);
    }
}

// specrail: verifies specs/cli/judge.spec.md § 3.4 Material
test "the judge is shown the leaf as context prints it, and the tests that verify it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const specs = [_]project.SourceFile{
        .{ .path = "specs/root.spec.md", .content = "Root context.\n" },
        .{ .path = "specs/a.spec.md", .content =
        \\Context of a.
        \\
        \\---
        \\
        \\# § 1 Login
        \\
        \\How login works.
        \\
        \\## § 1.1 Password
        \\
        \\It MUST accept a password.
        \\
        \\## § 1.2 Google
        \\
        \\It MUST accept Google.
        \\
        },
    };
    const sources = [_]project.SourceFile{
        .{ .path = "src/b_test.zig", .content =
        \\// specrail: verifies specs/a.spec.md § 1.1 Password
        \\test "b" {
        \\    // specrail: see specs/a.spec.md § 1.2 Google
        \\    try b();
        \\}
        \\
        },
        .{ .path = "src/a_test.zig", .content =
        \\// specrail: verifies specs/a.spec.md § 1.2 Google
        \\test "other" {}
        \\
        \\// specrail: verifies specs/a.spec.md § 1.1 Password
        \\test "a" {
        \\    try a();
        \\}
        \\
        },
    };
    const an = try check.analyze(arena, .{ .spec_files = &specs, .source_files = &sources }, 0);
    const m = try material(arena, an, "specs", &sources, .{ .file = 1, .section = 1 });
    try testing.expectEqualStrings(
        \\<!-- specs/root.spec.md:1 -->
        \\Root context.
        \\
        \\<!-- specs/a.spec.md:1 -->
        \\Context of a.
        \\
        \\<!-- specs/a.spec.md:5 -->
        \\# § 1 Login
        \\
        \\How login works.
        \\
        \\<!-- specs/a.spec.md:9 -->
        \\## § 1.1 Password
        \\
        \\It MUST accept a password.
        \\
    , m.context);
    try expectTests(m.tests, &.{
        .{ "src/a_test.zig", 5, "test \"a\" {\n    try a();\n}" },
        .{ "src/b_test.zig", 2, "test \"b\" {\n    try b();\n}" },
    });
}

// specrail: verifies specs/cli/judge.spec.md § 3.4 Material
test "for a cell, the judge is shown only the tests that cover it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const spec_file: project.SourceFile = .{ .path = "specs/a.spec.md", .content =
        \\# § 1 Sync
        \\```toml
        \\platforms = ["ios", "android"]
        \\```
        \\It MUST sync.
        \\
    };
    const verifies = "// specrail: verifies specs/a.spec.md § 1 Sync\n";
    const sources = [_]project.SourceFile{
        .{ .path = "android/t.kt", .content = verifies ++ "fun android() {}\n" },
        .{ .path = "ios/t.swift", .content = verifies ++ "func ios() {}\n" },
    };
    const declared = [_]config.Platform{
        .{ .name = "ios", .line = 1, .include = &.{"ios/**"} },
        .{ .name = "android", .line = 4, .include = &.{"android/**"} },
    };
    const an = try check.analyze(arena, .{
        .spec_files = &.{spec_file},
        .source_files = &sources,
        .platforms = &declared,
    }, 0);
    const cell: Subject = .{ .file = 0, .section = 0, .platform = 0 };
    const ios = try material(arena, an, "specs", &sources, cell);
    try expectTests(ios.tests, &.{.{ "ios/t.swift", 2, "func ios() {}" }});
}

// specrail: verifies specs/cli/judge.spec.md § 2.1 Subjects to judge
test "the judge asks about each done leaf a reference names, and each done cell one covers" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const spec_file: project.SourceFile = .{ .path = "specs/a.spec.md", .content =
        \\# § 1 Login
        \\## § 1.1 Password
        \\
        \\It MUST accept a password.
        \\
        \\## § 1.2 Google
        \\
        \\It MUST accept Google.
        \\
        \\## § 1.3 Apple
        \\```toml
        \\status = "planned"
        \\```
        \\It MUST accept Apple.
        \\
        \\# § 2 Clients
        \\```toml
        \\platforms = ["ios", "android"]
        \\```
        \\## § 2.1 Sync
        \\
        \\It MUST sync.
        \\
        \\## § 2.2 Menus
        \\```toml
        \\status_android = "planned"
        \\```
        \\It MUST show menus.
        \\
    };
    const verifies = "// specrail: verifies specs/a.spec.md § ";
    const sources = [_]project.SourceFile{
        .{ .path = "src/t.zig", .content = verifies ++ "1.1 Password\n\n" ++
            verifies ++ "1.3 Apple\n" },
        .{ .path = "ios/t.swift", .content = verifies ++ "2.1 Sync\n" ++
            verifies ++ "2.2 Menus\n" },
        .{ .path = "android/t.kt", .content = verifies ++ "2.2 Menus\n" },
    };
    const declared = [_]config.Platform{
        .{ .name = "ios", .line = 1, .include = &.{"ios/**"} },
        .{ .name = "android", .line = 4, .include = &.{"android/**"} },
    };
    const an = try check.analyze(arena, .{
        .spec_files = &.{spec_file},
        .source_files = &sources,
        .platforms = &declared,
    }, 0);
    // Not § 1.2 Google, which no test names, nor § 1.3 Apple, which is
    // planned; not Android's cell of § 2.1 Sync, which no test covers, nor
    // of § 2.2 Menus, which is planned there.
    try testing.expectEqualSlices(Subject, &.{
        .{ .file = 0, .section = 1 },
        .{ .file = 0, .section = 5, .platform = 0 },
        .{ .file = 0, .section = 6, .platform = 0 },
    }, try subjects(arena, an));
}
