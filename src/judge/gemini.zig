//! The `gemini` provider (`specs/cli/judge.spec.md` § 8.1): Google's Gemini
//! Developer API, whose Decisions API answers many closed questions about
//! one input in one request, each with the probability of each answer.
//!
//! The input is one JSON object, so that a question can name its parts by
//! their keys: `requirement`, the specification, and `test`, the tests. Each
//! question is a choice between `yes` and `no`, with criteria that say what
//! each means. Tried on tests that follow their requirement and tests that
//! drifted from it, that told them apart more sharply than a yes-or-no
//! question about one text did. `specrail.toml` can word the question and
//! the criteria otherwise.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = std.json;

const ask = @import("ask.zig");
const replies = @import("replies.zig");
const templates = @import("wording.zig");

const field = replies.field;
const parse = replies.parse;

/// Where the Decisions API takes requests.
pub const url = "https://generativelanguage.googleapis.com/v1beta/decisions";

/// What judge needs of the Decisions API.
pub const api: ask.Api = .{ .request = request, .answers = answers, .retryDelay = retryDelay };

/// How the question is worded unless `specrail.toml` words it otherwise.
pub const wording = templates.standard;

/// The request that asks all the questions of `a` about its input at once,
/// each named for its place: `q1`, `q2` and so on.
pub fn request(arena: Allocator, a: ask.Asking) Allocator.Error!ask.Request {
    var out: std.Io.Writer.Allocating = .init(arena);
    // Writing to memory fails only for want of it.
    writeBody(arena, &out.writer, a) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
    };
    const key: std.http.Header = .{ .name = "x-goog-api-key", .value = a.key };
    const headers = try arena.dupe(std.http.Header, &.{key});
    return .{ .url = url, .headers = headers, .body = out.written() };
}

fn writeBody(
    arena: Allocator,
    w: *std.Io.Writer,
    a: ask.Asking,
) (Allocator.Error || std.Io.Writer.Error)!void {
    var input: std.Io.Writer.Allocating = .init(arena);
    const in = &input.writer;
    try in.writeAll("{\"requirement\":");
    try json.Stringify.encodeJsonString(a.requirement, .{}, in);
    try in.writeAll(",\"test\":");
    try json.Stringify.encodeJsonString(a.tests, .{}, in);
    try in.writeAll("}");
    try w.writeAll("{\"model\":");
    try json.Stringify.encodeJsonString(a.model, .{}, w);
    try w.writeAll(",\"input\":[{\"type\":\"text\",\"text\":");
    try json.Stringify.encodeJsonString(input.written(), .{}, w);
    try w.writeAll("}],\"questions\":{");
    for (a.questions, 1..) |q, n| {
        if (n > 1) try w.writeByte(',');
        const on = if (q.platform) |p| try arena.print(" on the platform {s}", .{p}) else "";
        const instructions = try templates.ask(arena, a.wording.question, .{
            .keyword = q.word,
            .sentence = q.sentence,
            .clause = q.clause,
            .on_platform = on,
        });
        try w.print("\"q{d}\":{{\"type\":\"choice\",\"instructions\":", .{n});
        try json.Stringify.encodeJsonString(instructions, .{}, w);
        try w.writeAll(",\"criteria\":{\"yes\":");
        try json.Stringify.encodeJsonString(a.wording.yes_means, .{}, w);
        try w.writeAll(",\"no\":");
        try json.Stringify.encodeJsonString(a.wording.no_means, .{}, w);
        try w.writeAll("}}");
    }
    try w.writeAll("}}");
}

/// The confidences that `reply` gives to `yes` for each of `count`
/// questions, or why it gives none.
pub fn answers(arena: Allocator, reply: ask.Reply, count: usize) Allocator.Error!ask.Answers {
    if (reply.status != 200) return .{ .failed = try failure(arena, reply) };
    return replies.yesConfidences(arena, reply.body, count);
}

/// The seconds that the error in `body` asks to wait before retrying, as
/// Google's APIs give it in a `RetryInfo` detail, rounded up; null when it
/// asks for none.
pub fn retryDelay(arena: Allocator, body: []const u8) Allocator.Error!?u64 {
    const doc = try parse(arena, body) orelse return null;
    const err = field(doc, "error") orelse return null;
    const details = field(err, "details") orelse return null;
    if (details != .array) return null;
    for (details.array.items) |d| {
        const delay = field(d, "retryDelay") orelse continue;
        if (delay != .string) continue;
        const text = delay.string;
        if (!std.mem.endsWith(u8, text, "s")) continue;
        const seconds = std.fmt.parseFloat(f64, text[0 .. text.len - 1]) catch continue;
        if (!(seconds >= 0 and seconds < 1e9)) continue;
        return @intFromFloat(@ceil(seconds));
    }
    return null;
}

/// Why the API answered `reply`, which is not an answer.
fn failure(arena: Allocator, reply: ask.Reply) Allocator.Error![]const u8 {
    const doc = try parse(arena, reply.body);
    const message = if (doc) |d| if (field(d, "error")) |e| field(e, "message") else null else null;
    if (message) |m| if (m == .string) {
        return arena.print("the API answered with status {d}: {s}", .{ reply.status, m.string });
    };
    return arena.print("the API answered with status {d}", .{reply.status});
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

// specrail: verifies specs/cli/judge.spec.md § 8.1 Gemini
test "one request asks the Decisions API all of a subject's questions, with the key in a header" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const r = try request(arena, .{
        .provider = .gemini,
        .model = "gemini-decision-1",
        .key = "secret",
        .requirement = "It MUST say \"hi\".",
        .tests = "t.zig, from line 2:\n\ntest {}",
        .wording = wording,
        .questions = &.{
            .{ .word = "MUST", .sentence = "It [[MUST]] say \"hi\".", .clause = "It [[MUST]] say" },
            .{
                .word = "MUST",
                .sentence = "It [[MUST]] say \"hi\".",
                .clause = "It [[MUST]] say",
                .platform = "ios",
            },
        },
    });
    try testing.expectEqualStrings(url, r.url);
    try testing.expectEqual(@as(usize, 1), r.headers.len);
    try testing.expectEqualStrings("x-goog-api-key", r.headers[0].name);
    try testing.expectEqualStrings("secret", r.headers[0].value);
    try testing.expect(std.mem.find(u8, r.body, "secret") == null);
    const body = try json.parseFromSliceLeaky(json.Value, arena, r.body, .{});
    try testing.expectEqualStrings("gemini-decision-1", field(body, "model").?.string);
    // The input is one JSON object, whose keys the questions name.
    const blocks = field(body, "input").?.array.items;
    try testing.expectEqual(@as(usize, 1), blocks.len);
    const text = field(blocks[0], "text").?.string;
    const input = try json.parseFromSliceLeaky(json.Value, arena, text, .{});
    try testing.expectEqualStrings("It MUST say \"hi\".", field(input, "requirement").?.string);
    try testing.expectEqualStrings("t.zig, from line 2:\n\ntest {}", field(input, "test").?.string);
    const questions = field(body, "questions").?.object;
    try testing.expectEqual(@as(usize, 2), questions.count());
    for ([_][]const u8{ "q1", "q2" }) |name| {
        const q = questions.get(name).?;
        try testing.expectEqualStrings("choice", field(q, "type").?.string);
        const criteria = field(q, "criteria").?.object;
        try testing.expectEqual(@as(usize, 2), criteria.count());
        try testing.expectEqualStrings(wording.yes_means, criteria.get("yes").?.string);
        try testing.expectEqualStrings(wording.no_means, criteria.get("no").?.string);
    }
    const second = field(questions.get("q2").?, "instructions").?.string;
    try testing.expect(std.mem.find(u8, second, "It [[MUST]] say \"hi\".") != null);
    try testing.expect(std.mem.find(u8, second, "verify that part on the platform ios?") != null);
}

test "an error fails with the API's message, and asks for its retry delay" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const blocked = "{\"error\":{\"code\":\"safety\",\"message\":\"Input blocked.\"}}";
    try testing.expectEqualStrings(
        "the API answered with status 400: Input blocked.",
        (try answers(arena, .{ .status = 400, .body = blocked }, 1)).failed,
    );
    try testing.expectEqualStrings(
        "the API answered with status 503",
        (try answers(arena, .{ .status = 503, .body = "" }, 1)).failed,
    );
    try testing.expectEqual(@as(?u64, null), try retryDelay(arena, blocked));
}
