//! Reading what the providers' decision APIs answer, which is alike from
//! one provider to the next: JSON with an answer for each question, named
//! as the request named it, and for a choice, the probability of each
//! option.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = std.json;

const ask = @import("ask.zig");

/// The confidence that `body`, an answer to `count` questions named `q1`,
/// `q2` and so on, each a choice between `yes` and `no`, gives to `yes` for
/// each of them, or why it gives none.
pub fn yesConfidences(
    arena: Allocator,
    body: []const u8,
    count: usize,
) Allocator.Error!ask.Answers {
    const doc = try parse(arena, body) orelse return .{ .failed = "the API's answer is not JSON" };
    const all = field(doc, "answers") orelse
        return .{ .failed = "the API's answer has no answers" };
    const out = try arena.alloc(u8, count);
    for (out, 1..) |*c, n| {
        const name = try arena.print("q{d}", .{n});
        const one = field(all, name) orelse {
            const msg = "the API gave no answer to question {s}";
            return .{ .failed = try arena.print(msg, .{name}) };
        };
        const yes = number(if (field(one, "probabilities")) |p| field(p, "yes") else null) orelse {
            const msg = "the API's answer to {s} has no probability";
            return .{ .failed = try arena.print(msg, .{name}) };
        };
        if (!(yes >= 0 and yes <= 1)) {
            const msg = "the API's answer to {s} gives a probability out of range";
            return .{ .failed = try arena.print(msg, .{name}) };
        }
        c.* = percent(yes);
    }
    return .{ .ok = out };
}

/// The probability `p` as a whole percent, rounded down. A probability
/// written with two decimals comes out as written: 0.29 is 29, though the
/// nearest double to it is a little less.
pub fn percent(p: f64) u8 {
    const scaled = @floor(p * 100 + 1e-9);
    return @intFromFloat(std.math.clamp(scaled, 0, 100));
}

/// `body` as JSON; null when it is not JSON.
pub fn parse(arena: Allocator, body: []const u8) Allocator.Error!?json.Value {
    return json.parseFromSliceLeaky(json.Value, arena, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

/// The member `name` of `v`, when `v` is an object that has one.
pub fn field(v: json.Value, name: []const u8) ?json.Value {
    if (v != .object) return null;
    return v.object.get(name);
}

/// The number `v` holds, if it holds one.
pub fn number(v: ?json.Value) ?f64 {
    return switch (v orelse return null) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => null,
    };
}

/// The string `v` holds, if it holds one.
pub fn string(v: ?json.Value) ?[]const u8 {
    return switch (v orelse return null) {
        .string => |s| s,
        else => null,
    };
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

// specrail: verifies specs/cli/judge.spec.md § 3.6 Confidence
test "each answer's confidence is the probability of yes, in percent, rounded down" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body =
        \\{"answers":{
        \\  "q2":{"type":"choice","choice":"no","probabilities":{"yes":0.29,"no":0.71},
        \\        "confidence":0.71},
        \\  "q1":{"type":"choice","choice":"yes","probabilities":{"no":0,"yes":1},
        \\        "confidence":1},
        \\  "q3":{"type":"choice","choice":"no","probabilities":{"yes":0.015,"no":0.985},
        \\        "confidence":0.985}},
        \\ "usage":{"total_input_tokens":12,"total_output_tokens":0,"total_tokens":12}}
    ;
    const got = try yesConfidences(arena, body, 3);
    try testing.expectEqualSlices(u8, &.{ 100, 29, 1 }, got.ok);
    try testing.expectEqual(@as(u8, 57), percent(0.57));
    try testing.expectEqual(@as(u8, 100), percent(1));
    try testing.expectEqual(@as(u8, 0), percent(0.001));
}

test "an answer that is missing or out of range fails with the reason" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const one = "{\"answers\":{\"q1\":{\"type\":\"choice\",\"probabilities\":{\"yes\":0.5}}}}";
    try testing.expectEqualStrings(
        "the API gave no answer to question q2",
        (try yesConfidences(arena, one, 2)).failed,
    );
    const wild = "{\"answers\":{\"q1\":{\"type\":\"choice\",\"probabilities\":{\"yes\":7}}}}";
    try testing.expectEqualStrings(
        "the API's answer to q1 gives a probability out of range",
        (try yesConfidences(arena, wild, 1)).failed,
    );
    try testing.expectEqualStrings(
        "the API's answer is not JSON",
        (try yesConfidences(arena, "<html>", 1)).failed,
    );
}
