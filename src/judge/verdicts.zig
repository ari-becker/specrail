//! `specrail.verdicts`: the judge's answers, a lockfile in the project root
//! that is committed with the specs and the tests. Each subject's answers are
//! filed under a key computed from what the judge was shown, so they stand
//! until that changes, and check reads them without calling the model.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const diag = @import("../diag.zig");
const judge = @import("judge.zig");
const links = @import("../spec/links.zig");
const refs = @import("../spec/refs.zig");
const spec = @import("../spec/spec.zig");
const Wording = @import("wording.zig").Wording;

/// The file, in the project root.
pub const file_name = "specrail.verdicts";

/// The newest format of the file, which this release writes. Format 2 names
/// the provider and the model on each line, and leaves them out of the key;
/// format 1 held them in the key alone.
pub const format = 2;

/// The version of what the judge is shown and asked. A verdict given under
/// another version answered another question, so every key holds it. A test
/// pins it with the whole request judge sends about a fixed project, so that
/// whoever changes that request decides whether to raise it.
pub const judgment_version = 1;

/// A subject's key: the SHA-256 digest of what the judge was shown about
/// it, in hexadecimal.
pub const Key = [64]u8;

/// The number of hexadecimal digits in a key.
const key_digits = @typeInfo(Key).array.len;

/// One line of the file: the answers about one subject.
pub const Verdict = struct {
    key: Key,
    /// The platform of a cell; null for a leaf without a scope.
    platform: ?[]const u8,
    /// The provider and the model that gave the verdict. Empty in a line of
    /// format 1, which names them only in its key, until it is read against
    /// the project's subjects.
    provider: []const u8 = "",
    model: []const u8 = "",
    /// Whether `specrail judge --accept` overrode a doubt.
    accepted: bool,
    /// The confidence in each requirement, in percent, in the order of
    /// their keywords in the leaf.
    confidences: []const u8,
    /// The leaf, as the line names it.
    leaf: refs.Form,
    /// The 1-based line it is on; 0 for one not read from a file.
    line: u32 = 0,
};

/// The verdicts of a file in a format this release reads.
pub const Verdicts = struct {
    /// The format the file was written in.
    format: u64 = format,
    /// In the order of their lines.
    lines: []const Verdict = &.{},
    /// What is wrong with the lines that are not verdicts, or repeat a key.
    diagnostics: []const diag.Diagnostic = &.{},
    /// Of `diagnostics`, those of the lines that are not verdicts, a first
    /// line that names no format among them: judge would lose them if it
    /// wrote the file again.
    unreadable: []const diag.Diagnostic = &.{},
};

/// What reading the file gives.
pub const Parsed = union(enum) {
    /// The file names a format newer than this release knows: the format.
    newer: u64,
    ok: Verdicts,
};

/// Reads `text`, the content of the file.
pub fn parse(arena: Allocator, text: []const u8) Allocator.Error!Parsed {
    var lines: std.ArrayList(Verdict) = .empty;
    errdefer lines.deinit(arena);
    var found: diag.List = .empty;
    errdefer found.deinit(arena);
    var unreadable: diag.List = .empty;
    errdefer unreadable.deinit(arena);
    var it = std.mem.splitScalar(u8, text, '\n');
    var number: u32 = 0;
    // A file whose first line names no format is read as the newest.
    var version: u64 = format;
    while (it.next()) |raw| {
        if (it.index == null and raw.len == 0) break;
        number += 1;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (number == 1) {
            version = formatOf(line) orelse {
                const msg = "the first line must name the format, as 'format {d}' does";
                const d = try malformed(arena, .malformed_format_line, 1, msg, .{format});
                try found.append(arena, d);
                try unreadable.append(arena, d);
                continue;
            };
            if (version > format) return .{ .newer = version };
            continue;
        }
        const v = switch (try readLine(arena, line, version)) {
            .err => |msg| {
                const d = try malformed(arena, .malformed_verdict_line, number, "{s}", .{msg});
                try found.append(arena, d);
                try unreadable.append(arena, d);
                continue;
            },
            .ok => |v| v,
        };
        const before = for (lines.items) |earlier| {
            if (sameJudge(earlier, v) and std.mem.eql(u8, &earlier.key, &v.key)) {
                break earlier.line;
            }
        } else null;
        if (before) |at| {
            const code: diag.Code = .duplicate_verdict;
            const d = if (v.provider.len == 0) d: {
                const msg = "key {s} is on line {d} already";
                break :d try malformed(arena, code, number, msg, .{ &v.key, at });
            } else d: {
                const msg = "key {s}, from {s} {s}, is on line {d} already";
                const args = .{ &v.key, v.provider, v.model, at };
                break :d try malformed(arena, code, number, msg, args);
            };
            try found.append(arena, d);
            continue;
        }
        var with_line = v;
        with_line.line = number;
        try lines.append(arena, with_line);
    }
    return .{ .ok = .{
        .format = version,
        .lines = try lines.toOwnedSlice(arena),
        .diagnostics = try found.toOwnedSlice(arena),
        .unreadable = try unreadable.toOwnedSlice(arena),
    } };
}

/// Whether `a` and `b` name the same provider and model.
pub fn sameJudge(a: Verdict, b: Verdict) bool {
    return std.mem.eql(u8, a.provider, b.provider) and std.mem.eql(u8, a.model, b.model);
}

/// The error at line `line` of the file.
fn malformed(
    arena: Allocator,
    code: diag.Code,
    line: u32,
    comptime fmt: []const u8,
    args: anytype,
) Allocator.Error!diag.Diagnostic {
    return .{
        .path = file_name,
        .line = line,
        .column = 1,
        .severity = .err,
        .code = code,
        .message = try arena.print(fmt, args),
    };
}

/// The format a format line names; null for any other line.
fn formatOf(line: []const u8) ?u64 {
    const prefix = "format ";
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    const digits = line[prefix.len..];
    if (digits.len == 0 or digits[0] == '0') return null;
    for (digits) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(u64, digits, 10) catch null;
}

/// A verdict line read, or why it is not one.
const LineResult = union(enum) {
    err: []const u8,
    ok: Verdict,
};

/// Reads a line after the format line, in the format `version` names.
fn readLine(arena: Allocator, line: []const u8, version: u64) Allocator.Error!LineResult {
    const one = version == 1;
    const shape = if (one)
        "a verdict is a key, a platform or '-', judged or accepted, the confidences and the " ++
            "leaf, separated by single spaces"
    else
        "a verdict is a key, a platform or '-', a provider, a model, judged or accepted, the " ++
            "confidences and the leaf, separated by single spaces";
    var fields: [6][]const u8 = undefined;
    const count: usize = if (one) 4 else 6;
    var rest = line;
    for (fields[0..count]) |*f| {
        const space = std.mem.findScalar(u8, rest, ' ') orelse return .{ .err = shape };
        f.* = rest[0..space];
        rest = rest[space + 1 ..];
        if (f.len == 0) return .{ .err = shape };
    }
    const k, const platform = .{ fields[0], fields[1] };
    const provider, const model = if (one) .{ "", "" } else .{ fields[2], fields[3] };
    const word, const confidences = .{ fields[count - 2], fields[count - 1] };
    if (rest.len == 0 or rest[0] == ' ') return .{ .err = shape };
    const bad_key = "the key must be 64 lowercase hexadecimal digits";
    if (k.len != key_digits) return .{ .err = bad_key };
    for (k) |c| {
        if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return .{ .err = bad_key };
    }
    for (platform) |c| {
        if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-') {
            const msg = "the platform must be '-' or a platform's name, in lowercase";
            return .{ .err = msg };
        }
    }
    const accepted = std.mem.eql(u8, word, "accepted");
    if (!accepted and !std.mem.eql(u8, word, "judged")) {
        return .{ .err = try arena.print("'{s}' must be judged or accepted", .{word}) };
    }
    const percents = (try readConfidences(arena, confidences)) orelse return .{
        .err = "the confidences must be whole percents from 0 to 100, separated by commas",
    };
    const leaf = switch (refs.parseForm(rest, .required)) {
        .ok => |f| f,
        .err => |msg| {
            return .{ .err = try arena.print("the leaf is not in reference form: {s}", .{msg}) };
        },
    };
    return .{ .ok = .{
        .key = k[0..key_digits].*,
        .platform = if (std.mem.eql(u8, platform, "-")) null else platform,
        .provider = provider,
        .model = model,
        .accepted = accepted,
        .confidences = percents,
        .leaf = leaf,
    } };
}

/// The percents of `text`, whole numbers from 0 to 100 separated by commas;
/// null when it is not that.
fn readConfidences(arena: Allocator, text: []const u8) Allocator.Error!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    var it = std.mem.splitScalar(u8, text, ',');
    while (it.next()) |n| {
        if (n.len == 0 or n.len > 3) return null;
        for (n) |c| if (!std.ascii.isDigit(c)) return null;
        const value = std.fmt.parseInt(u8, n, 10) catch return null;
        if (value > 100 or (n.len > 1 and n[0] == '0')) return null;
        try out.append(arena, value);
    }
    return try out.toOwnedSlice(arena);
}

/// What reading the file can fail with, besides a format it does not know.
pub const LoadError = Io.Dir.ReadFileAllocError || Allocator.Error;

/// Reads the file in the project root `root`; a missing file has no
/// verdicts.
pub fn load(arena: Allocator, io: Io, root: []const u8) LoadError!Parsed {
    const path = try std.Io.Dir.path.join(arena, &.{ root, file_name });
    const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch |e| switch (e) {
        error.FileNotFound => return .{ .ok = .{} },
        else => return e,
    };
    return parse(arena, text);
}

/// A verdict to write, with where its subject comes in the file's order.
pub const Entry = struct {
    verdict: Verdict,
    /// The index of the leaf among its file's sections.
    section: usize,
    /// For a cell, the index of its platform among the declared entries;
    /// null for a leaf without a scope, which comes first.
    platform: ?usize = null,
};

/// The file holding `entries`, in the newest format and the file's order.
pub fn write(arena: Allocator, entries: []const Entry) Allocator.Error![]const u8 {
    const sorted = try arena.dupe(Entry, entries);
    std.mem.sort(Entry, sorted, {}, comesFirst);
    const lines = try arena.alloc(Verdict, sorted.len);
    for (sorted, lines) |e, *v| v.* = e.verdict;
    return writeLines(arena, lines);
}

/// The file holding `lines`, in the newest format and in the order given.
pub fn writeLines(arena: Allocator, lines: []const Verdict) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    try out.print(arena, "format {d}\n", .{format});
    for (lines) |v| {
        const word = if (v.accepted) "accepted" else "judged";
        const fields = .{ &v.key, v.platform orelse "-", v.provider, v.model, word };
        try out.print(arena, "{s} {s} {s} {s} {s} ", fields);
        for (v.confidences, 0..) |c, i| {
            if (i > 0) try out.append(arena, ',');
            try out.print(arena, "{d}", .{c});
        }
        const leaf = .{ v.leaf.path, refs.section_sign, v.leaf.number, v.leaf.title };
        try out.print(arena, " {s} {s} {s} {s}\n", leaf);
    }
    return out.toOwnedSlice(arena);
}

/// Whether `a` comes before `b` in the file: by the path of the leaf's spec
/// file, then the leaf's place in it, then the platform, none first and the
/// others as declared, and the lines of one subject by the provider's name
/// and then the model's, byte by byte.
fn comesFirst(_: void, a: Entry, b: Entry) bool {
    switch (std.mem.order(u8, a.verdict.leaf.path, b.verdict.leaf.path)) {
        .lt => return true,
        .gt => return false,
        .eq => {},
    }
    if (a.section != b.section) return a.section < b.section;
    if (!std.meta.eql(a.platform, b.platform)) {
        const pa = a.platform orelse return true;
        const pb = b.platform orelse return false;
        return pa < pb;
    }
    switch (std.mem.order(u8, a.verdict.provider, b.verdict.provider)) {
        .lt => return true,
        .gt => return false,
        .eq => {},
    }
    return std.mem.order(u8, a.verdict.model, b.verdict.model) == .lt;
}

/// What a subject's key is computed from.
pub const KeyInput = struct {
    /// How the question is worded.
    wording: Wording,
    /// The platform of a cell; null for a leaf without a scope.
    platform: ?[]const u8,
    file: *const spec.SpecFile,
    /// The index of the leaf among the file's sections.
    leaf: usize,
    /// The tests, as the judge is shown them.
    tests: []const judge.Test,
};

/// The key of the subject `in` describes. It leaves out the provider and the
/// model, which the line names, so that it stands for what was judged alone.
pub fn key(arena: Allocator, in: KeyInput) Allocator.Error!Key {
    return keyAt(arena, in, judgment_version, null);
}

/// A provider and a model, as a key of format 1 held them.
pub const Judge = struct {
    provider: []const u8,
    model: []const u8,
};

/// The key that a file of format 1 filed the subject `in` describes under,
/// when `by` judged it: the same digest, after the provider's name and the
/// model's.
pub fn keyOfFormat1(arena: Allocator, in: KeyInput, by: Judge) Allocator.Error!Key {
    return keyAt(arena, in, judgment_version, by);
}

fn keyAt(arena: Allocator, in: KeyInput, version: u32, by: ?Judge) Allocator.Error!Key {
    var d: Digest = .{};
    if (by) |j| {
        d.piece(j.provider);
        d.piece(j.model);
    }
    d.number(version);
    d.piece(in.wording.question);
    d.piece(in.wording.yes_means);
    d.piece(in.wording.no_means);
    d.piece(in.platform orelse "-");
    try d.prose(arena, in.file, in.file.context);
    // The ancestors, from the top-level section down, then the leaf.
    const sections = in.file.sections;
    var chain: std.ArrayList(usize) = .empty;
    defer chain.deinit(arena);
    var up = sections[in.leaf].parent;
    while (up) |a| : (up = sections[a].parent) try chain.append(arena, a);
    d.number(chain.items.len);
    var i = chain.items.len;
    while (i > 0) {
        i -= 1;
        const a = sections[chain.items[i]];
        try d.prose(arena, in.file, .{ .start = a.own_start, .end = a.own_end });
    }
    const leaf = sections[in.leaf];
    try d.prose(arena, in.file, .{ .start = leaf.own_start, .end = leaf.own_end });
    d.number(in.tests.len);
    for (in.tests) |t| d.piece(try std.mem.join(arena, "\n", t.lines));
    var sum: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    d.sha.final(&sum);
    return std.fmt.bytesToHex(sum, .lower);
}

/// A SHA-256 digest of numbers and pieces of text, each piece after its
/// length, so that no two ways of cutting the same bytes into pieces digest
/// alike. A number is 8 bytes, little-endian.
const Digest = struct {
    sha: std.crypto.hash.sha2.Sha256 = .init(.{}),

    fn number(d: *Digest, n: u64) void {
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, n, .little);
        d.sha.update(&bytes);
    }

    fn piece(d: *Digest, bytes: []const u8) void {
        d.number(bytes.len);
        d.sha.update(bytes);
    }

    /// The lines `range` of `file`, without its citation lines and the
    /// blank lines at either end, joined with `\n`.
    fn prose(
        d: *Digest,
        arena: Allocator,
        file: *const spec.SpecFile,
        range: spec.Range,
    ) Allocator.Error!void {
        var kept: std.ArrayList([]const u8) = .empty;
        defer kept.deinit(arena);
        lines: for (file.lines[range.start..range.end], range.start + 1..) |l, n| {
            for (file.citations) |c| {
                if (c.line == n) continue :lines;
            }
            // A section link counts as its title, and a file link as nothing.
            try kept.append(arena, try links.keyed(arena, l, file.linksOn(@intCast(n))));
        }
        var start: usize = 0;
        var end = kept.items.len;
        while (start < end and spec.isBlank(kept.items[start])) start += 1;
        while (end > start and spec.isBlank(kept.items[end - 1])) end -= 1;
        d.piece(try std.mem.join(arena, "\n", kept.items[start..end]));
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

/// A key for the tests, of one digit 1 times over.
const key_1 = "1111111111111111111111111111111111111111111111111111111111111111";
/// A key for the tests, of one digit 2 times over.
const key_2 = "2222222222222222222222222222222222222222222222222222222222222222";
/// A key for the tests, of one digit 3 times over.
const key_3 = "3333333333333333333333333333333333333333333333333333333333333333";
/// A key for the tests, of one digit 4 times over.
const key_4 = "4444444444444444444444444444444444444444444444444444444444444444";
/// A key for the tests, of one digit 5 times over.
const key_5 = "5555555555555555555555555555555555555555555555555555555555555555";

/// A key for the tests, as `specrail.verdicts` holds one.
const key_a = "3f9a0c12d4e5b6a7366492c64d23393a74a416d6c50ca215b697b32e42fa16ec";
/// Another key for the tests.
const key_b = "9c41e07b2a6d5f306082369c5ad41ebed6ade500fd61b09dd9d70f5e965d8574";
/// `key_a` in capitals, which no key may be written in.
const key_a_upper = "3F9A0C12D4E5B6A7366492C64D23393A74A416D6C50CA215B697B32E42FA16EC";
/// The key of `keyOf(.{})`, pinned.
const key_pinned = "5f98f8ceab4905b1682da70192d035a7a449959f3b52acd175a50bf5bc3248b0";

const ask = @import("ask.zig");
const gemini_wording = @import("gemini.zig").wording;
const sandbox = @import("../testing/sandbox.zig");

/// The verdicts of `text`, which must read without errors.
fn readClean(arena: Allocator, text: []const u8) ![]const Verdict {
    const v = switch (try parse(arena, text)) {
        .newer => return error.TestUnexpectedResult,
        .ok => |v| v,
    };
    for (v.diagnostics) |d| std.debug.print("{d}: {s}\n", .{ d.line, d.message });
    try testing.expectEqual(@as(usize, 0), v.diagnostics.len);
    return v.lines;
}

// specrail: verifies specs/cli/judge.spec.md § 4.2 Format line
test "a verdicts file's first line is format, a space and its version, a positive integer" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // `judge` writes the format line first, verdicts or none, and this
    // spec defines format 2.
    try testing.expectEqualStrings("format 2\n", try write(arena, &.{}));
    const one = try write(arena, &.{.{ .verdict = .{
        .key = key_a.*,
        .platform = null,
        .provider = "gemini",
        .model = "gemini-decision-2",
        .accepted = false,
        .confidences = &.{97},
        .leaf = .{
            .path = "specs/a.spec.md",
            .sign = "§",
            .number = "1",
            .title = "One",
            .alt_sign = false,
        },
    }, .section = 0 }});
    try testing.expect(std.mem.startsWith(u8, one, "format 2\n" ++ key_a));
    // It reads back, with no verdicts after it.
    try testing.expectEqual(@as(usize, 0), (try readClean(arena, "format 2\n")).len);
    try testing.expectEqual(@as(usize, 0), (try readClean(arena, "format 2\r\n")).len);
    // Another positive integer still makes a format line, of a format
    // newer than this release reads.
    try testing.expectEqual(@as(u64, 12), (try parse(arena, "format 12\n")).newer);
    // Any other first line is not: another word, no space or two, or a
    // version that is not a positive integer.
    inline for (.{
        "formats 2", "Format 2",  "format",    "format2",   "format  2",
        "format 0",  "format -1", "format 02", "format 2x", "",
    }) |first| {
        try expectMalformed(first ++ "\n", 1, "the first line must name the format");
    }
}

// specrail: verifies specs/cli/judge.spec.md § 4.3 Line syntax
test "a verdict line holds the key, platform, provider, model, word, confidences and leaf" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const leaf_line = key_a ++ " - gemini gemini-decision-2 judged 97,88 " ++
        "specs/cli/init.spec.md § 1.1 Create config";
    const cell_line = key_b ++ " ios typesafe jev-1.14.0 accepted 61 " ++
        "specs/app/login.spec.md § 2.1 Remember the user";
    // Each field reads back, separated by single spaces.
    const lines = try readClean(arena, "format 2\r\n" ++ leaf_line ++ "\r\n" ++ cell_line ++ "\n");
    try testing.expectEqual(@as(usize, 2), lines.len);
    const leaf = lines[0];
    try testing.expectEqualStrings(key_a, &leaf.key);
    try testing.expectEqual(@as(?[]const u8, null), leaf.platform);
    try testing.expectEqualStrings("gemini", leaf.provider);
    try testing.expectEqualStrings("gemini-decision-2", leaf.model);
    try testing.expect(!leaf.accepted);
    try testing.expectEqualSlices(u8, &.{ 97, 88 }, leaf.confidences);
    try testing.expectEqualStrings("specs/cli/init.spec.md", leaf.leaf.path);
    try testing.expectEqualStrings("1.1", leaf.leaf.number);
    try testing.expectEqualStrings("Create config", leaf.leaf.title);
    try testing.expectEqual(@as(u32, 2), leaf.line);
    const cell = lines[1];
    try testing.expectEqualStrings(key_b, &cell.key);
    try testing.expectEqualStrings("ios", cell.platform.?);
    try testing.expectEqualStrings("typesafe", cell.provider);
    try testing.expectEqualStrings("jev-1.14.0", cell.model);
    try testing.expect(cell.accepted);
    try testing.expectEqualSlices(u8, &.{61}, cell.confidences);
    try testing.expectEqualStrings("specs/app/login.spec.md", cell.leaf.path);
    try testing.expectEqualStrings("Remember the user", cell.leaf.title);
    try testing.expectEqual(@as(u32, 3), cell.line);
    // `judge` writes each line the same way.
    const leaf_text = try write(arena, &.{.{ .verdict = leaf, .section = 0 }});
    try testing.expectEqualStrings("format 2\n" ++ leaf_line ++ "\n", leaf_text);
    const cell_text = try write(arena, &.{.{ .verdict = cell, .section = 0, .platform = 0 }});
    try testing.expectEqualStrings("format 2\n" ++ cell_line ++ "\n", cell_text);
    // A field missing, the provider and the model among them, or two spaces
    // between fields, is not a verdict line.
    const one = " specs/a.spec.md § 1 One";
    const no_leaf = "format 2\n" ++ key_a ++ " - gemini gemini-decision-2 judged 97";
    try expectMalformed(no_leaf, 2, "single spaces");
    // Without the provider and the model, a line's fields fall short, and
    // the leaf's path takes the place of the word.
    const short = "format 2\n" ++ key_a ++ " - judged 97" ++ one;
    try expectMalformed(short, 2, "'specs/a.spec.md' must be judged or accepted");
    const no_model = "format 2\n" ++ key_a ++ " - gemini judged 97" ++ one;
    try expectMalformed(no_model, 2, "'97' must be judged or accepted");
    const doubled = key_a ++ " - gemini  gemini-decision-2 judged 97" ++ one;
    try expectMalformed("format 2\n" ++ doubled, 2, "single spaces");
}

/// Fails unless reading `text` reports, at line `line`, an error that says
/// `needle`.
fn expectMalformed(text: []const u8, line: u32, needle: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const v = (try parse(arena_state.allocator(), text)).ok;
    for (v.diagnostics) |d| {
        const says = std.mem.find(u8, d.message, needle) != null;
        if (d.line == line and d.severity == .err and says) {
            try testing.expectEqualStrings(file_name, d.path);
            return;
        }
    }
    for (v.diagnostics) |d| std.debug.print("{d}: {s}\n", .{ d.line, d.message });
    return error.TestUnexpectedResult;
}

// specrail: verifies specs/cli/judge.spec.md § 4.10 Malformed lines
test "a line that is not a verdict, or repeats a key, provider and model, is an error at its line" {
    const leaf = " specs/a.spec.md § 1 One";
    try expectMalformed("formats 2\n", 1, "the first line must name the format");
    try expectMalformed("format 0\n", 1, "the first line must name the format");
    const header = "format 2\n";
    const by = " - gemini gemini-decision-2";
    try expectMalformed(header ++ key_a_upper ++ by ++ " judged 97" ++ leaf, 2, "64 lowercase");
    try expectMalformed(header ++ "3f9a0c12" ++ by ++ " judged 97" ++ leaf, 2, "64 lowercase");
    try expectMalformed(header ++ key_a ++ by ++ " judge 97" ++ leaf, 2, "judged or accepted");
    try expectMalformed(header ++ key_a ++ by ++ " judged 97,,8" ++ leaf, 2, "whole percents");
    try expectMalformed(header ++ key_a ++ by ++ " judged 101" ++ leaf, 2, "whole percents");
    const upper = " IOS gemini gemini-decision-2 judged 97";
    try expectMalformed(header ++ key_a ++ upper ++ leaf, 2, "platform");
    try expectMalformed(header ++ key_a ++ by ++ " judged 97", 2, "single spaces");
    try expectMalformed(header ++ key_a ++ " " ++ by ++ " judged 97" ++ leaf, 2, "single spaces");
    try expectMalformed(header ++ key_a ++ by ++ " judged 97 specs/a.spec.md", 2, "leaf");
    try expectMalformed(header ++ "\n" ++ key_a ++ by ++ " judged 97" ++ leaf, 2, "single spaces");
    // One key, provider and model on two lines; the first stays.
    const twice = header ++ key_a ++ by ++ " judged 97" ++ leaf ++ "\n" ++
        key_a ++ by ++ " judged 50" ++ leaf ++ "\n";
    const again = "key " ++ key_a ++ ", from gemini gemini-decision-2, is on line 2 already";
    try expectMalformed(twice, 3, again);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const v = (try parse(arena, twice)).ok;
    try testing.expectEqual(@as(usize, 1), v.lines.len);
    try testing.expectEqualSlices(u8, &.{97}, v.lines[0].confidences);
    // One key from two models is no repeat, and a cell's line has a key of
    // its own.
    const two_models = header ++ key_a ++ by ++ " judged 97" ++ leaf ++ "\n" ++
        key_a ++ " - gemini gemini-decision-1 judged 50" ++ leaf ++ "\n";
    try testing.expectEqual(@as(usize, 2), (try readClean(arena, two_models)).len);
}

// specrail: verifies specs/cli/judge.spec.md § 4.9 Newer formats
test "a file in a newer format is not read" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const parsed = try parse(arena_state.allocator(), "format 3\nanything at all\n");
    try testing.expectEqual(@as(u64, 3), parsed.newer);
}

// specrail: verifies specs/cli/judge.spec.md § 4.1 Location
test "the verdicts are in specrail.verdicts in the project root, and a missing file has none" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try testing.expectEqual(@as(usize, 0), (try load(arena, testing.io, root)).ok.lines.len);
    const line = key_a ++ " - gemini gemini-decision-2 judged 97 specs/a.spec.md § 1 One\n";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = file_name, .data = "format 2\n" ++ line });
    try testing.expectEqual(@as(usize, 1), (try load(arena, testing.io, root)).ok.lines.len);
}

// specrail: verifies specs/cli/judge.spec.md § 4.7 Order
test "the file lists subjects by spec file, then leaf, then platform as declared, then judge" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const made = struct {
        fn entry(
            k: []const u8,
            path: []const u8,
            section: usize,
            platform: ?usize,
            by: [2][]const u8,
        ) Entry {
            const names = [_][]const u8{ "windows", "ios" };
            return .{
                .verdict = .{
                    .key = k[0..key_digits].*,
                    .platform = if (platform) |p| names[p] else null,
                    .provider = by[0],
                    .model = by[1],
                    .accepted = std.mem.eql(u8, path, "specs/b.spec.md"),
                    .confidences = &.{ 90, 7 },
                    .leaf = .{
                        .path = path,
                        .sign = "§",
                        .number = "1",
                        .title = "One",
                        .alt_sign = false,
                    },
                },
                .section = section,
                .platform = platform,
            };
        }
    };
    const two = .{ "gemini", "gemini-decision-2" };
    // The lines of one subject by provider, then model, byte by byte.
    const entries = [_]Entry{
        made.entry(key_1, "specs/b.spec.md", 0, null, two),
        made.entry(key_2, "specs/a.spec.md", 3, 1, two),
        made.entry(key_3, "specs/a.spec.md", 3, null, .{ "typesafe", "jev-1.14.0" }),
        made.entry(key_3, "specs/a.spec.md", 3, null, two),
        made.entry(key_3, "specs/a.spec.md", 3, null, .{ "gemini", "gemini-decision-1" }),
        made.entry(key_4, "specs/a.spec.md", 3, 0, two),
        made.entry(key_5, "specs/a.spec.md", 1, null, two),
    };
    try testing.expectEqualStrings(
        \\format 2
        \\5555555555555555555555555555555555555555555555555555555555555555 - gemini gemini-decision-2 judged 90,7 specs/a.spec.md § 1 One
        \\3333333333333333333333333333333333333333333333333333333333333333 - gemini gemini-decision-1 judged 90,7 specs/a.spec.md § 1 One
        \\3333333333333333333333333333333333333333333333333333333333333333 - gemini gemini-decision-2 judged 90,7 specs/a.spec.md § 1 One
        \\3333333333333333333333333333333333333333333333333333333333333333 - typesafe jev-1.14.0 judged 90,7 specs/a.spec.md § 1 One
        \\4444444444444444444444444444444444444444444444444444444444444444 windows gemini gemini-decision-2 judged 90,7 specs/a.spec.md § 1 One
        \\2222222222222222222222222222222222222222222222222222222222222222 ios gemini gemini-decision-2 judged 90,7 specs/a.spec.md § 1 One
        \\1111111111111111111111111111111111111111111111111111111111111111 - gemini gemini-decision-2 accepted 90,7 specs/b.spec.md § 1 One
        \\
    , try write(arena, &entries));
}

/// A spec file to compute keys from.
const keyed_spec =
    \\Context of the file.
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
;

/// What a test computes a key from: the leaf `§ 1.1` of the spec file
/// `content` at `path`, with `tests`, as gemini-decision-1 judges it on
/// `platform`.
const Keyed = struct {
    path: []const u8 = "specs/a.spec.md",
    content: []const u8 = keyed_spec,
    platform: ?[]const u8 = null,
    tests: []const judge.Test = &one_test,
};

/// The key of `k`.
fn keyOf(k: Keyed) !Key {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var found: diag.List = .empty;
    defer found.deinit(arena);
    const file = try spec.parse(arena, k.path, k.content, .default, &found);
    return key(arena, .{
        .wording = gemini_wording,
        .platform = k.platform,
        .file = &file,
        .leaf = 1,
        .tests = k.tests,
    });
}

const one_test = [_]judge.Test{.{
    .path = "src/a_test.zig",
    .first = 2,
    .lines = &.{ "test \"a\" {", "    try a();", "}" },
}};

// specrail: verifies specs/cli/judge.spec.md § 4.4 Keys
test "a key digests the version, the wording, the platform, the prose and the tests alone" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try keyOf(.{});
    // Changing the digest changes every key, which needs a new judgment
    // version, so the digest is pinned.
    try testing.expectEqualStrings(key_pinned, &base);
    try testing.expectEqual(@as(usize, 64), base.len);
    for (base) |c| try testing.expect(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'));
    // It is the SHA-256 digest of the pieces, in this order: each piece of
    // text after its length, and each number, the version and the counts of
    // ancestor sections and of tests, as 8 bytes little-endian. The provider
    // and the model are not among them: the line names them.
    const Part = union(enum) { number: u64, text: []const u8 };
    const parts = [_]Part{
        .{ .number = judgment_version },
        .{ .text = gemini_wording.question },
        .{ .text = gemini_wording.yes_means },
        .{ .text = gemini_wording.no_means },
        .{ .text = "-" },
        .{ .text = "Context of the file." },
        .{ .number = 1 },
        .{ .text = "How login works." },
        .{ .text = "It MUST accept a password." },
        .{ .number = 1 },
        .{ .text = "test \"a\" {\n    try a();\n}" },
    };
    var sha: std.crypto.hash.sha2.Sha256 = .init(.{});
    for (parts) |part| {
        const bytes: []const u8 = switch (part) {
            .text => |t| t,
            .number => "",
        };
        const n: u64 = switch (part) {
            .text => |t| t.len,
            .number => |number| number,
        };
        var le: [8]u8 = undefined;
        std.mem.writeInt(u64, &le, n, .little);
        sha.update(&le);
        sha.update(bytes);
    }
    var sum: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    sha.final(&sum);
    try testing.expectEqualStrings(&std.fmt.bytesToHex(sum, .lower), &base);
    // The same on every machine: line endings and blank lines at either end
    // of a piece of prose change nothing.
    var crlf: std.ArrayList(u8) = .empty;
    for (keyed_spec) |c| {
        if (c == '\n') try crlf.append(arena, '\r');
        try crlf.append(arena, c);
    }
    try testing.expectEqualStrings(&base, &try keyOf(.{ .content = crlf.items }));
    const padded = "\n" ++ keyed_spec[0 .. keyed_spec.len - 1] ++ "\n\n\n";
    try testing.expectEqualStrings(&base, &try keyOf(.{ .content = padded }));
    // Nor do citation lines in the prose.
    const cited = try std.mem.replaceOwned(
        u8,
        arena,
        keyed_spec,
        "How login works.\n",
        "How login works.\nspecrail: see specs/b.spec.md § 1 Sessions\n",
    );
    try testing.expectEqualStrings(&base, &try keyOf(.{ .content = cited }));
    // Each piece counts.
    const changed = [_][]const u8{
        try std.mem.replaceOwned(u8, arena, keyed_spec, "a password", "a passphrase"),
        try std.mem.replaceOwned(u8, arena, keyed_spec, "login works", "logins work"),
        try std.mem.replaceOwned(u8, arena, keyed_spec, "of the file", "of a file"),
    };
    for (changed) |content| {
        const k = try keyOf(.{ .content = content });
        try testing.expect(!std.mem.eql(u8, &base, &k));
    }
    const ios = try keyOf(.{ .platform = "ios" });
    try testing.expect(!std.mem.eql(u8, &base, &ios));
    const no_tests = try keyOf(.{ .tests = &.{} });
    try testing.expect(!std.mem.eql(u8, &base, &no_tests));
    var other_test = one_test;
    other_test[0].lines = &.{ "test \"a\" {", "    try b();", "}" };
    const other = try keyOf(.{ .tests = &other_test });
    try testing.expect(!std.mem.eql(u8, &base, &other));
    var found: diag.List = .empty;
    defer found.deinit(arena);
    const file = try spec.parse(arena, "specs/a.spec.md", keyed_spec, .default, &found);
    var in: KeyInput = .{
        .wording = gemini_wording,
        .platform = null,
        .file = &file,
        .leaf = 1,
        .tests = &one_test,
    };
    try testing.expectEqualStrings(&base, &try key(arena, in));
    const next_version = try keyAt(arena, in, judgment_version + 1, null);
    try testing.expect(!std.mem.eql(u8, &base, &next_version));
    // Each part of the wording counts, so that new words ask anew.
    const reworded = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "{sentence}?", gemini_wording.yes_means, gemini_wording.no_means },
        .{ gemini_wording.question, "Yes.", gemini_wording.no_means },
        .{ gemini_wording.question, gemini_wording.yes_means, "No." },
    };
    for (reworded) |w| {
        const question, const yes_means, const no_means = w;
        in.wording = .{ .question = question, .yes_means = yes_means, .no_means = no_means };
        try testing.expect(!std.mem.eql(u8, &base, &try key(arena, in)));
    }
}

// specrail: verifies specs/cli/judge.spec.md § 4.4 Keys
test "a key takes the file's context, a parent's prose and the leaf's each without what may vary" {
    // Each of the three pieces of prose says `Login`, and ends a paragraph.
    const plain =
        \\Context, as Login says.
        \\
        \\---
        \\
        \\# § 1 Login
        \\
        \\How it works, as Login says.
        \\
        \\## § 1.1 Password
        \\
        \\It MUST accept a password, as Login says.
        \\
    ;
    const base = try keyOf(.{ .content = plain });
    const Same = struct { what: []const u8, with: []const u8 };
    const same = [_]Same{
        // A section link counts as its title, whatever its number.
        .{ .what = "as Login says", .with = "as [§ 1 Login](#-1-login) says" },
        .{
            .what = "as Login says",
            .with = "as [specs/b.spec.md § 7 Login](b.spec.md#-7-login) says",
        },
        // A file link counts as nothing.
        .{ .what = "as Login says", .with = "as Login[specs/b.spec.md](b.spec.md) says" },
        // A citation line is left out.
        .{ .what = "says.\n", .with = "says.\nspecrail: see specs/b.spec.md § 7 Logout\n" },
        // So are blank lines at either end.
        .{ .what = "says.\n", .with = "says.\n\n \n" },
        .{ .what = "\n\nHow", .with = "\n\n\n\nHow" },
        .{ .what = "\n\nIt", .with = "\n\n\n\nIt" },
        // And the carriage return at the end of a line.
        .{ .what = "\n", .with = "\r\n" },
    };
    for (same) |change| {
        const content = try std.mem.replaceOwned(
            u8,
            testing.allocator,
            plain,
            change.what,
            change.with,
        );
        defer testing.allocator.free(content);
        try testing.expect(!std.mem.eql(u8, plain, content));
        try testing.expectEqualStrings(&base, &try keyOf(.{ .content = content }));
    }
}

// specrail: verifies specs/cli/judge.spec.md § 4.5 Judgment version
test "a key holds the judgment version, so no verdict given under another version counts" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The version is a positive integer that specrail holds.
    try testing.expect(judgment_version >= 1);
    var found: diag.List = .empty;
    defer found.deinit(arena);
    const file = try spec.parse(arena, "specs/a.spec.md", keyed_spec, .default, &found);
    const in: KeyInput = .{
        .wording = gemini_wording,
        .platform = null,
        .file = &file,
        .leaf = 1,
        .tests = &one_test,
    };
    const now = try key(arena, in);
    try testing.expectEqualStrings(&now, &try keyAt(arena, in, judgment_version, null));
    // Under any other version the same subject has another key, so no
    // line recorded under this version counts under that one.
    for ([_]u32{ judgment_version + 1, judgment_version + 2 }) |version| {
        const then = try keyAt(arena, in, version, null);
        try testing.expect(!std.mem.eql(u8, &now, &then));
    }
}

/// The SHA-256 digest of the requests of `goldenRequests`, for each
/// judgment version in turn, the first for version 1. Whoever changes what
/// judge sends adds the digest of the new requests and raises
/// `judgment_version` to match, and never changes an earlier digest: a
/// verdict given under one version must not count under another.
const request_digests = [_][]const u8{
    "d906fe2293aeae0fd350d496ac93a1c8517bc1a75a470cbd5f0b053c5ffe8e6f",
};

/// What judge sends about a small fixed project, once with gemini and once
/// with typesafe, to a stand-in for the API that answers nothing.
fn goldenRequests(s: *sandbox.Sandbox) ![]const ask.Request {
    const arena = s.arena_state.allocator();
    const settings =
        \\spec_root      = "specs"
        \\judge_provider = "gemini"
        \\judge_model    = "gemini-decision-1"
        \\judge_question = "{keyword} / {sentence} / {clause}{on_platform}"
        \\judge_yes      = "Yes."
        \\judge_no       = "No."
        \\
        \\[[platforms]]
        \\name    = "ios"
        \\include = ["ios/**"]
        \\
    ;
    try s.write("specrail.toml", settings);
    try s.write("specs/root.spec.md", "The app.\n");
    try s.write("specs/a.spec.md",
        \\Context of a.
        \\
        \\---
        \\
        \\# § 1 Login
        \\```toml
        \\platforms = ["ios"]
        \\```
        \\How login works.
        \\
        \\## § 1.1 Password
        \\
        \\It MUST accept a password,
        \\and it MUST NOT log it.
        \\
    );
    try s.write("ios/login_test.swift",
        \\import XCTest
        \\
        \\// specrail: verifies specs/a.spec.md § 1.1 Password
        \\func testPassword() {
        \\    XCTAssert(login("a password"))
        \\    // specrail: see specs/a.spec.md § 1 Login
        \\
        \\    XCTAssertFalse(logged("a password"))
        \\}
        \\
        \\func testOther() {}
        \\
    );
    var env: std.process.Environ.Map = .init(arena);
    try env.put("GEMINI_API_KEY", "the-key");
    try env.put("TYPESAFE_API_KEY", "the-key");
    // No reply is needed: the request is what the test pins.
    var script: ask.Script = .{ .arena = arena, .replies = &.{} };
    _ = try s.runIn("", &.{"judge"}, .{ .environ = &env, .transport = script.transport() });
    const typesafe = try std.mem.replaceOwned(u8, arena, settings, "\"gemini\"", "\"typesafe\"");
    try s.write("specrail.toml", try std.mem.replaceOwned(
        u8,
        arena,
        typesafe,
        "gemini-decision-1",
        "jev-1.14.0",
    ));
    _ = try s.runIn("", &.{"judge"}, .{ .environ = &env, .transport = script.transport() });
    return script.requests.items;
}

test "the request judge sends about a fixed project is pinned byte for byte" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    const requests = try goldenRequests(&s);
    // A body holds no line breaks: those below only put each line the judge
    // is shown on a line of its own.
    const gemini_body =
        \\{"model":"gemini-decision-1","input":[{"type":"text","text":"{\"requirement\":\"
        \\<!-- specs/root.spec.md:1 -->\\n
        \\The app.\\n
        \\\\n
        \\<!-- specs/a.spec.md:1 -->\\n
        \\Context of a.\\n
        \\\\n
        \\<!-- specs/a.spec.md:5 -->\\n
        \\# § 1 Login\\n
        \\```toml\\n
        \\platforms = [\\\"ios\\\"]\\n
        \\```\\n
        \\How login works.\\n
        \\\\n
        \\<!-- specs/a.spec.md:11 -->\\n
        \\## § 1.1 Password\\n
        \\\\n
        \\It MUST accept a password,\\n
        \\and it MUST NOT log it.\",
        \\\"test\":\"ios/login_test.swift, from line 4:\\n
        \\\\n
        \\func testPassword() {\\n
        \\    XCTAssert(login(\\\"a password\\\"))\\n
        \\\\n
        \\    XCTAssertFalse(logged(\\\"a password\\\"))\\n
        \\}\"}"}],
    ;
    const typesafe_body =
        \\{"model":"jev-1.14.0","state":{"requirement":"
        \\<!-- specs/root.spec.md:1 -->\n
        \\The app.\n
        \\\n
        \\<!-- specs/a.spec.md:1 -->\n
        \\Context of a.\n
        \\\n
        \\<!-- specs/a.spec.md:5 -->\n
        \\# § 1 Login\n
        \\```toml\n
        \\platforms = [\"ios\"]\n
        \\```\n
        \\How login works.\n
        \\\n
        \\<!-- specs/a.spec.md:11 -->\n
        \\## § 1.1 Password\n
        \\\n
        \\It MUST accept a password,\n
        \\and it MUST NOT log it.",
        \\"test":"ios/login_test.swift, from line 4:\n
        \\\n
        \\func testPassword() {\n
        \\    XCTAssert(login(\"a password\"))\n
        \\\n
        \\    XCTAssertFalse(logged(\"a password\"))\n
        \\}"},
    ;
    const questions =
        \\"questions":{
        \\"q1":{"type":"choice","instructions":"MUST / It [[MUST]] accept a password,\n
        \\and it MUST NOT log it. / It [[MUST]] accept a password on the platform ios",
        \\"criteria":{"yes":"Yes.","no":"No."}},
        \\"q2":{"type":"choice","instructions":"MUST / It MUST accept a password,\n
        \\and it [[MUST]] NOT log it. / it [[MUST]] NOT log it. on the platform ios",
        \\"criteria":{"yes":"Yes.","no":"No."}}}}
    ;
    const expected = [_]struct { []const u8, std.http.Header, []const u8 }{
        .{
            "https://generativelanguage.googleapis.com/v1beta/decisions",
            .{ .name = "x-goog-api-key", .value = "the-key" },
            gemini_body ++ questions,
        },
        .{
            "https://api.typesafe.ai/v1/systemone",
            .{ .name = "authorization", .value = "Bearer the-key" },
            typesafe_body ++ questions,
        },
    };
    try testing.expectEqual(expected.len, requests.len);
    for (expected, requests) |want, got| {
        const url, const header, const body = want;
        try testing.expectEqualStrings(url, got.url);
        try testing.expectEqual(@as(usize, 1), got.headers.len);
        try testing.expectEqualStrings(header.name, got.headers[0].name);
        try testing.expectEqualStrings(header.value, got.headers[0].value);
        const unbroken = try std.mem.replaceOwned(u8, arena, body, "\n", "");
        try testing.expectEqualStrings(unbroken, got.body);
    }
}

// specrail: verifies specs/cli/judge.spec.md § 4.5 Judgment version
test "check counts a verdict given under this judgment version, and none given under another" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    const leaf = "# § 1 One\n\nIt MUST work.\n";
    try s.write("specrail.toml", "spec_root = \"specs\"\njudge_provider = \"gemini\"\n" ++
        "judge_model = \"gemini-decision-1\"\n");
    try s.write("specs/a.spec.md", leaf);
    try s.write("src/a_test.zig", "// specrail: verifies specs/a.spec.md § 1 One\ntest \"a\" {}\n");
    var found: diag.List = .empty;
    defer found.deinit(arena);
    const file = try spec.parse(arena, "specs/a.spec.md", leaf, .default, &found);
    const in: KeyInput = .{
        .wording = gemini_wording,
        .platform = null,
        .file = &file,
        .leaf = 0,
        .tests = &.{.{ .path = "src/a_test.zig", .first = 2, .lines = &.{"test \"a\" {}"} }},
    };
    // The same subject and the same passing verdict each time, filed under
    // the key that each judgment version gives the subject.
    for ([_]u32{ judgment_version, judgment_version + 1, judgment_version + 2, 0 }) |version| {
        errdefer std.debug.print("version: {d}\n", .{version});
        const line = "format 2\n{s} - gemini gemini-decision-1 judged 99 specs/a.spec.md § 1 One\n";
        const under = try keyAt(arena, in, version, null);
        try s.write("specrail.verdicts", try arena.print(line, .{&under}));
        const o = try s.runAtRoot(&.{"check"});
        if (version == judgment_version) {
            try testing.expectEqual(@as(u8, 0), o.code);
            try sandbox.expectContains(o.stdout, "1/1 subjects judged, 0 in doubt");
        } else {
            try testing.expectEqual(@as(u8, 1), o.code);
            try sandbox.expectContains(o.stdout, "error: § 1 One has no verdict");
            try sandbox.expectContains(o.stdout, "0/1 subjects judged");
        }
    }
}

// specrail: verifies specs/cli/judge.spec.md § 4.5 Judgment version
test "a change to the request judge sends needs a new judgment version" {
    var s = try sandbox.Sandbox.init();
    defer s.deinit();
    // What judge sends about a fixed project, as the test above pins it.
    const requests = try goldenRequests(&s);
    var sha: std.crypto.hash.sha2.Sha256 = .init(.{});
    for (requests) |got| {
        for ([_][]const u8{ got.url, got.headers[0].name, got.headers[0].value, got.body }) |part| {
            sha.update(part);
            sha.update("\n");
        }
    }
    var sum: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    sha.final(&sum);
    // One digest for each judgment version, the last for the current one: a
    // changed request passes only once its digest is added, and the version
    // raised to match.
    try testing.expectEqual(@as(usize, judgment_version), request_digests.len);
    const pinned = request_digests[judgment_version - 1];
    try testing.expectEqualStrings(pinned, &std.fmt.bytesToHex(sum, .lower));
    // No two versions share a digest.
    for (request_digests, 0..) |earlier, i| {
        for (request_digests[i + 1 ..]) |later| {
            try testing.expect(!std.mem.eql(u8, earlier, later));
        }
    }
}

// specrail: verifies specs/cli/judge.spec.md § 4.6 Stable keys
test "a key stays when the leaf is renumbered, retitled or moved, or a citation is rewritten" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const with_citation = try std.mem.replaceOwned(
        u8,
        arena,
        keyed_spec,
        "It MUST accept a password.\n",
        "It MUST accept a password.\nspecrail: see specs/b.spec.md § 1 Sessions\n",
    );
    const base = try keyOf(.{ .content = with_citation });
    const swaps = [_]struct { []const u8, []const u8 }{
        // The citation follows a section that moved.
        .{ "§ 1 Sessions", "§ 2 Logins" },
        // The leaf is renumbered and retitled.
        .{ "## § 1.1 Password", "## § 1.2 Passphrase" },
        // Its metadata changes.
        .{ "## § 1.1 Password\n", "## § 1.1 Password\n```toml\nx-owner = \"a\"\n```\n" },
    };
    for (swaps) |swap| {
        const old, const new = swap;
        const content = try std.mem.replaceOwned(u8, arena, with_citation, old, new);
        try testing.expectEqualStrings(&base, &try keyOf(.{ .content = content }));
    }
    // Its parent is renumbered and retitled, and the leaf with it.
    const parent = try std.mem.replaceOwned(u8, arena, with_citation, "§ 1 Login", "§ 2 Sign-in");
    const child = try std.mem.replaceOwned(u8, arena, parent, "## § 1.1", "## § 2.1");
    try testing.expectEqualStrings(&base, &try keyOf(.{ .content = child }));
    // Moved, with its tests moved too.
    var moved_test = one_test;
    moved_test[0].path = "test/login_test.zig";
    moved_test[0].first = 40;
    const moved: Keyed = .{
        .path = "specs/auth/a.spec.md",
        .content = with_citation,
        .tests = &moved_test,
    };
    try testing.expectEqualStrings(&base, &try keyOf(moved));
    // The lines around a test change nothing, nor does a parent file, which
    // the key does not hold.
    const around = try judge.testLines(arena, "t.zig",
        \\const helper = 1;
        \\// specrail: verifies specs/a.spec.md § 1.1 Password
        \\test "a" {
        \\    try a();
        \\}
        \\
        \\test "b" {}
    , 2);
    const kept: Keyed = .{ .content = with_citation, .tests = &.{around} };
    try testing.expectEqualStrings(&base, &try keyOf(kept));
}

/// The key of the one leaf of `content`, a spec file at `specs/a.spec.md`.
fn keyOfLeaf(arena: Allocator, content: []const u8) !Key {
    var found: diag.List = .empty;
    defer found.deinit(arena);
    const file = try spec.parse(arena, "specs/a.spec.md", content, .default, &found);
    return key(arena, .{
        .wording = .{ .question = "q", .yes_means = "y", .no_means = "n" },
        .platform = null,
        .file = &file,
        .leaf = 0,
        .tests = &.{},
    });
}

// specrail: verifies specs/format/links.spec.md § 7.5 Judge keys
test "a key takes a section link as its title and a file link as nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const leaf = "# § 1 One\n\nIt MUST hold, as {s} says, in {s}.\n";
    const base = try keyOfLeaf(arena, try arena.print(leaf, .{
        "[specs/b.spec.md § 1 Bee](b.spec.md#-1-bee)",
        "[specs/b.spec.md](b.spec.md)",
    }));
    // Renumbered, and in a file that moved: the same key.
    const moved = try keyOfLeaf(arena, try arena.print(leaf, .{
        "[specs/c/b.spec.md § 4 Bee](c/b.spec.md#-4-bee)",
        "[specs/c/b.spec.md](c/b.spec.md)",
    }));
    try testing.expectEqualStrings(&base, &moved);
    // Retitled: another key, since the title says what is meant.
    const retitled = try keyOfLeaf(arena, try arena.print(leaf, .{
        "[specs/b.spec.md § 1 Wasp](b.spec.md#-1-wasp)",
        "[specs/b.spec.md](b.spec.md)",
    }));
    try testing.expect(!std.mem.eql(u8, &base, &retitled));
}
