//! Metadata blocks as specrail writes them: the order fmt gives their keys,
//! their entries as the parser reads them, and a block written anew in fmt's
//! canonical form. fmt, claim, release, mv and swap share it, so a block one
//! of them writes is one fmt leaves alone.

const std = @import("std");
const Allocator = std.mem.Allocator;

const toml = @import("toml.zig");

/// Keys whose values fmt rewrites, in the order fmt writes them. Any other key
/// keeps its value as written.
pub const known_keys = [_][]const u8{
    "status",
    "due",
    "assigned",
    "assigned-until",
    "dependencies",
};

/// Whether fmt knows `key`, rather than it being an extension key.
pub fn isKnown(key: []const u8) bool {
    for (known_keys) |k| {
        if (std.mem.eql(u8, k, key)) return true;
    }
    return false;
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

/// A metadata block in fmt's canonical form: the known keys in fmt's order,
/// then the extension keys as they came, each `=` one space after the longest
/// key, every line ending in `newline` but the closing fence, which ends in
/// `last_ending`. Empty when there are no keys.
pub fn render(
    arena: Allocator,
    lines: []const Line,
    newline: []const u8,
    last_ending: []const u8,
) Allocator.Error![]const u8 {
    if (lines.len == 0) return "";
    var ordered: std.ArrayList(Line) = .empty;
    defer ordered.deinit(arena);
    for (known_keys) |k| {
        for (lines) |l| {
            if (std.mem.eql(u8, l.key, k)) try ordered.append(arena, l);
        }
    }
    for (lines) |l| {
        if (!isKnown(l.key)) try ordered.append(arena, l);
    }
    var width: usize = 0;
    for (ordered.items) |l| width = @max(width, l.key.len);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    try out.print(arena, "```toml{s}", .{newline});
    for (ordered.items) |l| {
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

test "entries are read as the parser reads them, and invalid TOML is null" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const read = (try entries(arena.allocator(), &.{ "status = \"done\"", "x-n = 1" }, "\n")).?;
    try testing.expectEqual(@as(usize, 2), read.len);
    try testing.expectEqualStrings("status", read[0].key);
    try testing.expectEqualStrings("1", read[1].text);
    try testing.expect(try entries(arena.allocator(), &.{"nonsense"}, "\n") == null);
}
