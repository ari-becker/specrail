//! Metadata blocks as specrail writes them: the order fmt gives their keys,
//! their entries as the parser reads them, and a block written anew in fmt's
//! canonical form. fmt, claim, release, mv and swap share it, so a block one
//! of them writes is one fmt leaves alone.

const std = @import("std");
const Allocator = std.mem.Allocator;

const spec = @import("spec.zig");
const toml = @import("toml.zig");

/// The keys about a section as a whole that come first in a block, in the
/// order fmt writes them. `dependencies` comes after the per-platform keys.
const first_keys = [_][]const u8{
    "platforms",
    "status",
    "due",
    "assigned",
    "assigned-until",
    "unjudged",
};

/// Whether fmt knows `key`, rather than it being an extension key. fmt writes
/// the string values of the keys it knows as basic strings.
pub fn isKnown(key: []const u8) bool {
    for (first_keys) |k| {
        if (std.mem.eql(u8, k, key)) return true;
    }
    return std.mem.eql(u8, key, "dependencies") or spec.splitKey(key) != null;
}

/// Where a key goes in a block: the keys about the section as a whole, then
/// each platform's keys, by the platform's name, then `dependencies`, then
/// extension keys, which keep the order they were written in.
const Place = struct {
    group: u8,
    platform: []const u8 = "",
    rank: usize = 0,

    fn of(key: []const u8) Place {
        for (first_keys, 0..) |k, i| {
            if (std.mem.eql(u8, k, key)) return .{ .group = 0, .rank = i };
        }
        if (spec.splitKey(key)) |k| {
            return .{ .group = 1, .platform = k.platform, .rank = k.base.rank() };
        }
        if (std.mem.eql(u8, key, "dependencies")) return .{ .group = 2 };
        return .{ .group = 3 };
    }
};

/// Whether the key `a` goes before the key `b` in fmt's order.
pub fn keyLess(_: void, a: []const u8, b: []const u8) bool {
    const pa = Place.of(a);
    const pb = Place.of(b);
    if (pa.group != pb.group) return pa.group < pb.group;
    switch (std.mem.order(u8, pa.platform, pb.platform)) {
        .lt => return true,
        .gt => return false,
        .eq => return pa.rank < pb.rank,
    }
}

/// Puts the entries of `block` in fmt's order. The sort is stable, so
/// extension keys keep the order they were written in.
pub fn sortEntries(block: []toml.Entry) void {
    std.mem.sort(toml.Entry, block, {}, entryLess);
}

fn entryLess(_: void, a: toml.Entry, b: toml.Entry) bool {
    return keyLess({}, a.key, b.key);
}

fn lineLess(_: void, a: Line, b: Line) bool {
    return keyLess({}, a.key, b.key);
}

/// A `key = value` line to write, with its value as it is to be written.
pub const Line = struct {
    key: []const u8,
    value: []const u8,
};

/// The entries of a metadata block, from `lines`, the lines between its fences
/// as the parser reads them, joined by `newline`; null when they are not valid
/// TOML. A value read with a carriage return the parser drops from the end of
/// a line would keep it, and written back, it would join the line ending and
/// change the value.
pub fn entries(
    arena: Allocator,
    lines: []const []const u8,
    newline: []const u8,
) Allocator.Error!?[]const toml.Entry {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(arena);
    for (lines, 0..) |l, k| {
        if (k > 0) try text.appendSlice(arena, newline);
        try text.appendSlice(arena, l);
    }
    // The entries point into the text, so it stays allocated.
    const owned = try text.toOwnedSlice(arena);
    return switch (try toml.parse(arena, owned)) {
        .ok => |doc| doc.entries,
        .err => null,
    };
}

/// The entries `of` as `key = value` lines to write, with their values as
/// written.
pub fn linesOf(arena: Allocator, of: []const toml.Entry) Allocator.Error![]Line {
    const out = try arena.alloc(Line, of.len);
    for (of, out) |e, *l| l.* = .{ .key = e.key, .value = e.text };
    return out;
}

/// A metadata block in fmt's canonical form: its keys in fmt's order, each
/// `=` one space after the longest key, every line ending in `newline` but
/// the closing fence, which ends in `last_ending`. Empty when there are no
/// keys.
pub fn render(
    arena: Allocator,
    lines: []const Line,
    newline: []const u8,
    last_ending: []const u8,
) Allocator.Error![]const u8 {
    if (lines.len == 0) return "";
    const ordered = try arena.dupe(Line, lines);
    defer arena.free(ordered);
    std.mem.sort(Line, ordered, {}, lineLess);
    var width: usize = 0;
    for (ordered) |l| width = @max(width, l.key.len);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    try out.print(arena, "```toml{s}", .{newline});
    for (ordered) |l| {
        try out.appendSlice(arena, l.key);
        try out.appendNTimes(arena, ' ', width - l.key.len);
        try out.print(arena, " = {s}{s}", .{ l.value, newline });
    }
    try out.print(arena, "```{s}", .{last_ending});
    return out.toOwnedSlice(arena);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "a block is written with fmt's key order and its = signs aligned" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const lines = [_]Line{
        .{ .key = "x-owner", .value = "\"a\"" },
        .{ .key = "assigned", .value = "\"bob\"" },
        .{ .key = "status", .value = "\"planned\"" },
    };
    const block = try render(arena.allocator(), &lines, "\n", "");
    try testing.expectEqualStrings(
        "```toml\nstatus   = \"planned\"\nassigned = \"bob\"\nx-owner  = \"a\"\n```",
        block,
    );
    try testing.expectEqualStrings("", try render(arena.allocator(), &.{}, "\n", "\n"));
}

// specrail: verifies specs/cli/fmt.spec.md § 3.2 Key order
test "per-platform keys go together by platform, between the section's keys and dependencies" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const lines = [_]Line{
        .{ .key = "x-b", .value = "1" },
        .{ .key = "dependencies", .value = "[]" },
        .{ .key = "assigned-until_windows", .value = "2026-11-17T16:00:00Z" },
        .{ .key = "status_windows", .value = "\"planned\"" },
        .{ .key = "x-a", .value = "2" },
        .{ .key = "assigned_windows", .value = "\"agent-7\"" },
        .{ .key = "excluded_android", .value = "\"no\"" },
        .{ .key = "status", .value = "\"done\"" },
        .{ .key = "platforms", .value = "[\"clients\"]" },
    };
    const block = try render(arena.allocator(), &lines, "\n", "\n");
    try testing.expectEqualStrings(
        \\```toml
        \\platforms              = ["clients"]
        \\status                 = "done"
        \\excluded_android       = "no"
        \\status_windows         = "planned"
        \\assigned_windows       = "agent-7"
        \\assigned-until_windows = 2026-11-17T16:00:00Z
        \\dependencies           = []
        \\x-b                    = 1
        \\x-a                    = 2
        \\```
        \\
    , block);
}

// specrail: verifies specs/cli/fmt.spec.md § 3.2 Key order
test "every key has its place: the section's, each platform's by name, dependencies, extensions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // Every key the order names, given out of order, with the platforms'
    // keys out of the order of their names, and x-z before x-a.
    const lines = [_]Line{
        .{ .key = "dependencies", .value = "[]" },
        .{ .key = "status_windows", .value = "\"planned\"" },
        .{ .key = "assigned-until", .value = "2026-11-17T16:00:00Z" },
        .{ .key = "x-z", .value = "1" },
        .{ .key = "due", .value = "2027-03-01" },
        .{ .key = "assigned_ios", .value = "\"agent-3\"" },
        .{ .key = "excluded_android", .value = "\"No passwords on Android\"" },
        .{ .key = "assigned_windows", .value = "\"agent-9\"" },
        .{ .key = "platforms", .value = "[\"clients\"]" },
        .{ .key = "status_ios", .value = "\"in-progress\"" },
        .{ .key = "assigned", .value = "\"agent-7\"" },
        .{ .key = "assigned-until_ios", .value = "2026-11-17T18:00:00Z" },
        .{ .key = "x-a", .value = "2" },
        .{ .key = "due_ios", .value = "2027-04-01" },
        .{ .key = "excluded_ios", .value = "\"never\"" },
        .{ .key = "status", .value = "\"planned\"" },
    };
    const block = try render(arena.allocator(), &lines, "\n", "\n");
    try testing.expectEqualStrings(
        \\```toml
        \\platforms          = ["clients"]
        \\status             = "planned"
        \\due                = 2027-03-01
        \\assigned           = "agent-7"
        \\assigned-until     = 2026-11-17T16:00:00Z
        \\excluded_android   = "No passwords on Android"
        \\excluded_ios       = "never"
        \\status_ios         = "in-progress"
        \\due_ios            = 2027-04-01
        \\assigned_ios       = "agent-3"
        \\assigned-until_ios = 2026-11-17T18:00:00Z
        \\status_windows     = "planned"
        \\assigned_windows   = "agent-9"
        \\dependencies       = []
        \\x-z                = 1
        \\x-a                = 2
        \\```
        \\
    , block);
}

// specrail: verifies specs/cli/judge.spec.md § 6.3 Key order
test "unjudged comes after assigned-until, for the section and for each platform" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const lines = [_]Line{
        .{ .key = "unjudged_ios", .value = "\"no simulator\"" },
        .{ .key = "assigned-until_ios", .value = "2026-11-17T16:00:00Z" },
        .{ .key = "unjudged", .value = "\"in testdata/\"" },
        .{ .key = "assigned-until", .value = "2026-11-17T16:00:00Z" },
        .{ .key = "status", .value = "\"done\"" },
        .{ .key = "excluded_ios", .value = "\"no\"" },
    };
    const block = try render(arena.allocator(), &lines, "\n", "\n");
    try testing.expectEqualStrings(
        \\```toml
        \\status             = "done"
        \\assigned-until     = 2026-11-17T16:00:00Z
        \\unjudged           = "in testdata/"
        \\excluded_ios       = "no"
        \\assigned-until_ios = 2026-11-17T16:00:00Z
        \\unjudged_ios       = "no simulator"
        \\```
        \\
    , block);
}

test "entries are read as the parser reads them, and invalid TOML is null" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const read = (try entries(arena.allocator(), &.{ "status = \"done\"", "x-n = 1" }, "\n")).?;
    try testing.expectEqual(@as(usize, 2), read.len);
    try testing.expectEqualStrings("status", read[0].key);
    try testing.expectEqualStrings("1", read[1].text);
    try testing.expect(try entries(arena.allocator(), &.{"nonsense"}, "\n") == null);
}
