//! `specrail judge`: asks a model whether the tests that verify a leaf prove
//! it. What it asks about are its subjects: built work that check already
//! counts as covered.

const std = @import("std");
const Allocator = std.mem.Allocator;

const check = @import("check.zig");
const config = @import("config.zig");
const context = @import("context.zig");
const diag = @import("diag.zig");
const platforms = @import("platforms.zig");
const project = @import("project.zig");
const refs = @import("refs.zig");
const spec = @import("spec.zig");
const verdicts = @import("verdicts.zig");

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
                if (s.effective == .done and s.references > 0 and !exempt(sf, si, null)) {
                    try out.append(arena, .{ .file = fi, .section = si });
                }
                continue :sections;
            };
            var it = cells.iterator(.{});
            while (it.next()) |p| {
                const name = an.platforms[p].name;
                const done = platforms.cellStatus(sf, si, name) == .done;
                if (done and s.cell_references[p] > 0 and !exempt(sf, si, name)) {
                    try out.append(arena, .{ .file = fi, .section = si, .platform = p });
                }
            }
        }
    }
    return out.toOwnedSlice(arena);
}

/// Whether an `unjudged` key on the section at `i` of `sf`, or on a section
/// above it, takes it out of judging, or its cell for `platform`.
fn exempt(sf: *const spec.SpecFile, i: usize, platform: ?[]const u8) bool {
    var at: ?usize = i;
    while (at) |s| : (at = sf.sections[s].parent) {
        const m = sf.sections[s].metadata orelse continue;
        if (m.unjudged != null) return true;
        if (platform) |p| if (m.platformKey(.unjudged, p) != null) return true;
    }
    return false;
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
    return .{
        .context = try context.reading(arena, an, spec_root, sf, subject.section),
        .tests = try testsOf(arena, an, sources, subject),
    };
}

/// The tests whose reference groups name the leaf of `subject`, or for a
/// cell cover it, in order of path and line, as the judge is shown them.
pub fn testsOf(
    arena: Allocator,
    an: check.Analysis,
    sources: []const project.SourceFile,
    subject: Subject,
) Allocator.Error![]const Test {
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
    return tests.toOwnedSlice(arena);
}

/// What check found of a subject that has requirements.
pub const Judgment = struct {
    /// The index of the subject's spec file.
    file: usize,
    /// Whether a line of `specrail.verdicts` holds answers for it.
    verdict: bool = false,
    /// Whether one of its requirements is in doubt.
    doubted: bool = false,
};

/// Reports, in `an`, what judge.spec.md § 7 has check report of the
/// verdicts `recorded` for the project `an` analyzed, whose scanned files
/// are `sources`, and gives what it found of each subject that has
/// requirements.
pub fn enforce(
    arena: Allocator,
    an: *check.Analysis,
    sources: []const project.SourceFile,
    j: config.Judge,
    recorded: verdicts.Verdicts,
) Allocator.Error![]const Judgment {
    var e: Enforcer = .{ .arena = arena, .analysis = an, .judge = j, .recorded = recorded };
    for (recorded.diagnostics) |d| try an.diagnostics.append(arena, d);
    try e.noteExemptions();
    var out: std.ArrayList(Judgment) = .empty;
    errdefer out.deinit(arena);
    for (try subjects(arena, an.*)) |s| {
        const reqs = try spec.requirements(arena, &an.specs[s.file], s.section);
        // A subject without requirements has nothing to ask about.
        if (reqs.len == 0) continue;
        try out.append(arena, try e.judgment(s, reqs, try testsOf(arena, an.*, sources, s)));
    }
    return out.toOwnedSlice(arena);
}

/// What check reports of the verdicts of one project.
const Enforcer = struct {
    arena: Allocator,
    analysis: *check.Analysis,
    judge: config.Judge,
    recorded: verdicts.Verdicts,

    fn report(
        e: *Enforcer,
        d: diag.Diagnostic,
        comptime fmt: []const u8,
        args: anytype,
    ) Allocator.Error!void {
        var with = d;
        with.message = try e.arena.print(fmt, args);
        try e.analysis.diagnostics.append(e.arena, with);
    }

    /// Notes each exemption at the heading of the section that sets it.
    fn noteExemptions(e: *Enforcer) Allocator.Error!void {
        for (e.analysis.specs) |sf| {
            sections: for (sf.sections) |s| {
                const m = s.metadata orelse continue :sections;
                const at: diag.Diagnostic = .{
                    .path = sf.path,
                    .line = s.line,
                    .column = 1,
                    .severity = .note,
                    .message = "",
                };
                if (m.unjudged) |why| {
                    const args = .{ s.number, s.title, why };
                    try e.report(at, "§ {s} {s} is not judged: {s}", args);
                }
                keys: for (m.platform_keys) |k| {
                    if (k.base != .unjudged) continue :keys;
                    const args = .{ s.number, s.title, k.platform, k.value.text };
                    try e.report(at, "§ {s} {s} is not judged on {s}: {s}", args);
                }
            }
        }
    }

    /// Reports what is wrong with the verdict of `s`, whose requirements are
    /// `reqs` and whose tests are `tests`, and says what was found of it.
    fn judgment(
        e: *Enforcer,
        s: Subject,
        reqs: []const spec.Requirement,
        tests: []const Test,
    ) Allocator.Error!Judgment {
        const sf = &e.analysis.specs[s.file];
        const leaf = sf.sections[s.section];
        const platform = if (s.platform) |p| e.analysis.platforms[p].name else null;
        const k = try verdicts.key(e.arena, .{
            .provider = e.judge.provider.name(),
            .model = e.judge.model,
            .platform = platform,
            .file = sf,
            .leaf = s.section,
            .tests = tests,
        });
        const about: About = .{
            .heading = .{
                .path = sf.path,
                .line = leaf.line,
                .column = 1,
                .severity = .err,
                .message = "",
            },
            .leaf = leaf,
            .platform_words = if (platform) |p| try e.arena.print(" on {s}", .{p}) else "",
        };
        var found: Judgment = .{ .file = s.file };
        const v = for (e.recorded.lines) |v| {
            if (std.mem.eql(u8, &v.key, &k)) break v;
        } else {
            const args = .{ leaf.number, leaf.title, about.platform_words };
            try e.report(about.heading, "§ {s} {s} has no verdict{s}: run specrail judge", args);
            return found;
        };
        if (v.confidences.len != reqs.len) {
            try e.mismatch(about, v, reqs.len);
            return found;
        }
        found.verdict = true;
        if (v.accepted) {
            try e.accepted(about, v);
            return found;
        }
        found.doubted = try e.doubts(about, reqs, v.confidences);
        return found;
    }

    /// Reports the line `v`, which gives a different number of confidences
    /// than its subject has requirements, `count`.
    fn mismatch(
        e: *Enforcer,
        about: About,
        v: verdicts.Verdict,
        count: usize,
    ) Allocator.Error!void {
        const line: diag.Diagnostic = .{
            .path = verdicts.file_name,
            .line = v.line,
            .column = 1,
            .severity = .err,
            .message = "",
            .subject = about.heading.path,
        };
        const msg = "§ {s} {s} has {d} {s}{s}, but the line gives {d} {s}: run specrail judge";
        try e.report(line, msg, .{
            about.leaf.number,
            about.leaf.title,
            count,
            if (count == 1) "requirement" else "requirements",
            about.platform_words,
            v.confidences.len,
            if (v.confidences.len == 1) "confidence" else "confidences",
        });
    }

    /// Notes at the leaf's heading that its verdict `v` was accepted.
    fn accepted(e: *Enforcer, about: About, v: verdicts.Verdict) Allocator.Error!void {
        var note = about.heading;
        note.severity = .note;
        const lowest = std.mem.min(u8, v.confidences);
        const msg = "§ {s} {s}: its verdict{s} was accepted, at {d}% for its least certain " ++
            "requirement";
        const leaf = about.leaf;
        try e.report(note, msg, .{ leaf.number, leaf.title, about.platform_words, lowest });
    }

    /// Reports, at its keyword, each requirement of `reqs` whose confidence
    /// in `confidences` is under the minimum; whether there was one.
    fn doubts(
        e: *Enforcer,
        about: About,
        reqs: []const spec.Requirement,
        confidences: []const u8,
    ) Allocator.Error!bool {
        const min = e.judge.confidence_min;
        var any = false;
        for (reqs, confidences) |q, c| {
            if (c >= min) continue;
            any = true;
            var at = about.heading;
            at.line = q.line;
            at.column = q.column;
            const msg = "'{s}' is in doubt{s}: the judge is {d}% sure the tests prove it, " ++
                "under the minimum of {d}%";
            try e.report(at, msg, .{ q.word, about.platform_words, c, min });
        }
        return any;
    }
};

/// The subject a diagnostic is about: an error at its leaf's heading, the
/// leaf, and ` on <platform>` for a cell.
const About = struct {
    heading: diag.Diagnostic,
    leaf: spec.Section,
    /// ` on <platform>` for a cell, and nothing for a leaf without a scope.
    platform_words: []const u8,
};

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

/// A test's first line and its lines joined with `\n`, as a test expects
/// them.
const Lines = struct { first: u32, lines: []const u8 };

// specrail: verifies specs/cli/judge.spec.md § 2.1 Subjects to judge
// specrail: verifies specs/cli/judge.spec.md § 6.2 What an exemption covers
test "an exemption takes its section, the sections below it, and their cells out of judging" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const spec_file: project.SourceFile = .{ .path = "specs/a.spec.md", .content =
        \\# § 1 Exempt
        \\```toml
        \\unjudged = "the output lives in testdata/"
        \\```
        \\## § 1.1 Below
        \\
        \\It MUST work.
        \\
        \\# § 2 Clients
        \\```toml
        \\platforms = ["ios", "android"]
        \\```
        \\## § 2.1 Sync
        \\```toml
        \\unjudged_ios = "the simulator cannot run it"
        \\```
        \\It MUST sync.
        \\
    };
    const verifies = "// specrail: verifies specs/a.spec.md § ";
    const sources = [_]project.SourceFile{
        .{ .path = "src/t.zig", .content = verifies ++ "1.1 Below\n" },
        .{ .path = "ios/t.swift", .content = verifies ++ "2.1 Sync\n" },
        .{ .path = "android/t.kt", .content = verifies ++ "2.1 Sync\n" },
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
    try testing.expectEqualSlices(Subject, &.{
        .{ .file = 0, .section = 3, .platform = 1 },
    }, try subjects(arena, an));
}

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

/// A project for the tests of what check reports of verdicts.
const Judged = struct {
    specs: []const project.SourceFile,
    sources: []const project.SourceFile,
    platforms: []const config.Platform = &.{},
};

/// The judge the tests use, with the default minimum.
const gemini: config.Judge = .{ .provider = .gemini, .model = "gemini-decision-1" };

/// A verdict a test records.
const Recorded = struct {
    subject: Subject,
    accepted: bool = false,
    confidences: []const u8,
};

/// The verdicts file holding `recorded` for the project `p`, as judge writes
/// it.
fn verdictsFor(arena: Allocator, p: Judged, recorded: []const Recorded) ![]const u8 {
    const an = try check.analyze(arena, .{
        .spec_files = p.specs,
        .source_files = p.sources,
        .platforms = p.platforms,
    }, 0);
    var entries: std.ArrayList(verdicts.Entry) = .empty;
    defer entries.deinit(arena);
    for (recorded) |r| {
        const sf = &an.specs[r.subject.file];
        const leaf = sf.sections[r.subject.section];
        const platform = if (r.subject.platform) |i| p.platforms[i].name else null;
        const k = try verdicts.key(arena, .{
            .provider = gemini.provider.name(),
            .model = gemini.model,
            .platform = platform,
            .file = sf,
            .leaf = r.subject.section,
            .tests = try testsOf(arena, an, p.sources, r.subject),
        });
        try entries.append(arena, .{
            .verdict = .{
                .key = k,
                .platform = platform,
                .accepted = r.accepted,
                .confidences = r.confidences,
                .leaf = .{
                    .path = sf.path,
                    .sign = refs.section_sign,
                    .number = leaf.number,
                    .title = leaf.title,
                    .alt_sign = false,
                },
            },
            .section = r.subject.section,
            .platform = r.subject.platform,
        });
    }
    return verdicts.write(arena, entries.items);
}

/// check's analysis of `p`, judged with the verdicts file `text`, and `min`
/// as the minimum confidence; without the judge when `min` is null.
fn checkJudged(arena: Allocator, p: Judged, min: ?u8, text: []const u8) !check.Analysis {
    var j = gemini;
    if (min) |m| j.confidence_min = m;
    return check.analyze(arena, .{
        .spec_files = p.specs,
        .source_files = p.sources,
        .platforms = p.platforms,
        .judge = if (min == null) null else j,
        .verdicts = (try verdicts.parse(arena, text)).ok,
    }, 0);
}

/// Where a diagnostic is, and what it is.
const Said = struct {
    path: []const u8 = "specs/a.spec.md",
    line: u32,
    column: u32 = 1,
    severity: diag.Severity,
};

/// Fails unless `an` has a diagnostic `at` that says `needle`.
fn expectSaid(an: check.Analysis, at: Said, needle: []const u8) !void {
    for (an.diagnostics.items) |d| {
        const here = std.mem.eql(u8, d.path, at.path) and d.line == at.line and
            d.column == at.column and d.severity == at.severity;
        if (here and std.mem.find(u8, d.message, needle) != null) return;
    }
    for (an.diagnostics.items) |d| {
        std.debug.print("  {s}:{d}:{d}: {s}\n", .{ d.path, d.line, d.column, d.message });
    }
    return error.TestUnexpectedResult;
}

/// Fails if a diagnostic of `an` at line `line` of `specs/a.spec.md`, or
/// anywhere when `line` is null, says `needle`.
fn expectUnsaid(an: check.Analysis, line: ?u32, needle: []const u8) !void {
    for (an.diagnostics.items) |d| {
        const in_file = std.mem.eql(u8, d.path, "specs/a.spec.md");
        const here = if (line) |l| d.line == l and in_file else true;
        if (here and std.mem.find(u8, d.message, needle) != null) return error.TestUnexpectedResult;
    }
}

// specrail: verifies specs/cli/judge.spec.md § 7.2 Subjects not judged
// specrail: verifies specs/cli/judge.spec.md § 2.4 Nothing to ask
// specrail: verifies specs/cli/judge.spec.md § 4.10 Malformed lines
// specrail: verifies specs/cli/judge.spec.md § 1.1 Opting in
// specrail: verifies specs/cli/judge.spec.md § 7.6 Counts
test "check wants a verdict for each subject with a requirement, and one that fits it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const verifies = "// specrail: verifies specs/a.spec.md § ";
    const p: Judged = .{
        .specs = &.{.{ .path = "specs/a.spec.md", .content =
        \\# § 1 One
        \\
        \\It MUST work.
        \\
        \\# § 2 Two
        \\
        \\It SHOULD work.
        \\
        \\# § 3 Three
        \\```toml
        \\platforms = ["ios", "android"]
        \\```
        \\It MUST sync, and it SHALL log.
        \\
        }},
        .sources = &.{
            .{ .path = "src/t.zig", .content = verifies ++ "1 One\ntest \"one\" {}\n\n" ++
                verifies ++ "2 Two\ntest \"two\" {}\n" },
            .{ .path = "ios/t.swift", .content = verifies ++ "3 Three\nfunc three() {}\n" },
            .{ .path = "android/t.kt", .content = verifies ++ "3 Three\nfun three() {}\n" },
        },
        .platforms = &.{
            .{ .name = "ios", .line = 1, .include = &.{"ios/**"} },
            .{ .name = "android", .line = 4, .include = &.{"android/**"} },
        },
    };
    const text = try verdictsFor(arena, p, &.{
        .{ .subject = .{ .file = 0, .section = 2, .platform = 0 }, .confidences = &.{ 90, 95 } },
        .{ .subject = .{ .file = 0, .section = 2, .platform = 1 }, .confidences = &.{90} },
    });
    const an = try checkJudged(arena, p, 80, text);
    const none = "§ 1 One has no verdict: run specrail judge";
    try expectSaid(an, .{ .line = 1, .severity = .err }, none);
    // § 2 Two holds only a SHOULD, which no test is owed for.
    try expectUnsaid(an, 5, "verdict");
    try expectSaid(
        an,
        .{ .path = verdicts.file_name, .line = 3, .severity = .err },
        "§ 3 Three has 2 requirements on android, but the line gives 1 confidence: run " ++
            "specrail judge",
    );
    try testing.expectEqualSlices(Judgment, &.{
        .{ .file = 0 },
        .{ .file = 0, .verdict = true },
        .{ .file = 0 },
    }, an.judgments);
    // A project without the judge hears nothing of it.
    const unjudged = try checkJudged(arena, p, null, text);
    try expectUnsaid(unjudged, null, "verdict");
    try testing.expectEqual(@as(usize, 0), unjudged.judgments.len);
}

// specrail: verifies specs/cli/judge.spec.md § 7.3 Requirements in doubt
// specrail: verifies specs/cli/judge.spec.md § 7.4 Accepted verdicts
// specrail: verifies specs/cli/judge.spec.md § 1.3 Minimum confidence
test "check reports each requirement the judge doubts, at its keyword, unless it was accepted" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const verifies = "// specrail: verifies specs/a.spec.md § ";
    const p: Judged = .{
        .specs = &.{.{ .path = "specs/a.spec.md", .content =
        \\# § 1 Log
        \\
        \\It MUST log in. It SHALL log out.
        \\
        \\# § 2 Sync
        \\```toml
        \\platforms = ["ios"]
        \\```
        \\It MUST sync.
        \\
        \\# § 3 Taken
        \\
        \\It MUST be taken.
        \\
        }},
        .sources = &.{
            .{ .path = "src/t.zig", .content = verifies ++ "1 Log\ntest \"log\" {}\n\n" ++
                verifies ++ "3 Taken\ntest \"taken\" {}\n" },
            .{ .path = "ios/t.swift", .content = verifies ++ "2 Sync\nfunc sync() {}\n" },
        },
        .platforms = &.{.{ .name = "ios", .line = 1, .include = &.{"ios/**"} }},
    };
    const text = try verdictsFor(arena, p, &.{
        .{ .subject = .{ .file = 0, .section = 0 }, .confidences = &.{ 90, 60 } },
        .{ .subject = .{ .file = 0, .section = 1, .platform = 0 }, .confidences = &.{40} },
        .{ .subject = .{ .file = 0, .section = 2 }, .accepted = true, .confidences = &.{50} },
    });
    const strict = try checkJudged(arena, p, 80, text);
    try expectSaid(
        strict,
        .{ .line = 3, .column = 20, .severity = .err },
        "'SHALL' is in doubt: the judge is 60% sure the tests prove it, under the minimum of 80%",
    );
    try expectUnsaid(strict, 3, "'MUST' is in doubt");
    const sync: Said = .{ .line = 9, .column = 4, .severity = .err };
    try expectSaid(strict, sync, "'MUST' is in doubt on ios");
    try expectSaid(
        strict,
        .{ .line = 11, .severity = .note },
        "§ 3 Taken: its verdict was accepted, at 50% for its least certain requirement",
    );
    try expectUnsaid(strict, 13, "in doubt");
    try testing.expectEqualSlices(Judgment, &.{
        .{ .file = 0, .verdict = true, .doubted = true },
        .{ .file = 0, .verdict = true, .doubted = true },
        .{ .file = 0, .verdict = true },
    }, strict.judgments);
    // The minimum counts each time check runs.
    const lenient = try checkJudged(arena, p, 50, text);
    try expectUnsaid(lenient, 3, "in doubt");
    try expectSaid(lenient, sync, "'MUST' is in doubt on ios");
}

// specrail: verifies specs/cli/judge.spec.md § 7.5 Exemption notes
test "check notes each exemption where it is set, with its reason" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const verifies = "// specrail: verifies specs/a.spec.md § ";
    const p: Judged = .{
        .specs = &.{.{ .path = "specs/a.spec.md", .content =
        \\# § 1 Exempt
        \\```toml
        \\unjudged = "the output lives in testdata/"
        \\```
        \\## § 1.1 Below
        \\
        \\It MUST work.
        \\
        \\# § 2 Clients
        \\```toml
        \\platforms    = ["ios"]
        \\unjudged_ios = "the simulator cannot run it"
        \\```
        \\It MUST sync.
        \\
        }},
        .sources = &.{
            .{ .path = "src/t.zig", .content = verifies ++ "1.1 Below\ntest \"below\" {}\n" },
            .{ .path = "ios/t.swift", .content = verifies ++ "2 Clients\nfunc sync() {}\n" },
        },
        .platforms = &.{.{ .name = "ios", .line = 1, .include = &.{"ios/**"} }},
    };
    const an = try checkJudged(arena, p, 80, "format 1\n");
    const exempt_note = "§ 1 Exempt is not judged: the output lives in testdata/";
    try expectSaid(an, .{ .line = 1, .severity = .note }, exempt_note);
    try expectUnsaid(an, 5, "not judged");
    const ios_note = "§ 2 Clients is not judged on ios: the simulator cannot run it";
    try expectSaid(an, .{ .line = 9, .severity = .note }, ios_note);
    try expectUnsaid(an, null, "has no verdict");
    try expectUnsaid(try checkJudged(arena, p, null, "format 1\n"), null, "not judged");
}
