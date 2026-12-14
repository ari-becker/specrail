//! The `typesafe` provider (`specs/cli/judge.spec.md` § 8.2): Typesafe's
//! System One API, which serves the Jev models. Like Gemini's Decisions API,
//! it answers many closed questions about one input in one request, each
//! with the probability of each answer.
//!
//! The input, its `state`, can be any JSON value, so it is the object
//! `{"requirement", "test"}` itself, and a question names its parts by their
//! keys. Each question is a choice between `yes` and `no`, with criteria that
//! say what each means. `specrail.toml` can word the question and the
//! criteria otherwise.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = std.json;

const ask = @import("ask.zig");
const replies = @import("replies.zig");
const templates = @import("wording.zig");

/// Where System One takes requests.
pub const url = "https://api.typesafe.ai/v1/systemone";

/// What judge needs of System One.
pub const api: ask.Api = .{ .request = request, .answers = answers, .retryDelay = retryDelay };

/// How the question is worded unless `specrail.toml` words it otherwise:
/// as Gemini's is, which Jev told tests apart by as well, once the question
/// quotes the clause.
pub const wording = templates.standard;

/// The request that asks all the questions of `a` about its input at once,
/// each named for its place: `q1`, `q2` and so on.
pub fn request(arena: Allocator, a: ask.Asking) Allocator.Error!ask.Request {
    var out: std.Io.Writer.Allocating = .init(arena);
    // Writing to memory fails only for want of it.
    writeBody(arena, &out.writer, a) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
    };
    const bearer = try std.mem.concat(arena, u8, &.{ "Bearer ", a.key });
    const key: std.http.Header = .{ .name = "authorization", .value = bearer };
    const headers = try arena.dupe(std.http.Header, &.{key});
    return .{ .url = url, .headers = headers, .body = out.written(), .secret = bearer };
}

fn writeBody(
    arena: Allocator,
    w: *std.Io.Writer,
    a: ask.Asking,
) (Allocator.Error || std.Io.Writer.Error)!void {
    try w.writeAll("{\"model\":");
    try json.Stringify.encodeJsonString(a.model, .{}, w);
    try w.writeAll(",\"state\":{\"requirement\":");
    try json.Stringify.encodeJsonString(a.requirement, .{}, w);
    try w.writeAll(",\"test\":");
    try json.Stringify.encodeJsonString(a.tests, .{}, w);
    try w.writeAll("},\"questions\":{");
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

/// System One says how long to wait only in a `Retry-After` header, if at
/// all, never in its body.
pub fn retryDelay(_: Allocator, _: []const u8) Allocator.Error!?u64 {
    return null;
}

/// Why System One answered `reply`, which is not an answer: its `detail`,
/// a message, or for a request it could not read, a list of what is wrong.
fn failure(arena: Allocator, reply: ask.Reply) Allocator.Error![]const u8 {
    const doc = try replies.parse(arena, reply.body);
    const detail = if (doc) |d| replies.field(d, "detail") else null;
    const why: ?[]const u8 = if (detail) |d| switch (d) {
        .string => |s| s,
        .array => |list| if (list.items.len > 0)
            replies.string(replies.field(list.items[0], "msg"))
        else
            null,
        .object => replies.string(replies.field(d, "message")) orelse
            replies.string(replies.field(d, "code")),
        else => null,
    } else null;
    if (why) |w| return arena.print("the API answered with status {d}: {s}", .{ reply.status, w });
    return arena.print("the API answered with status {d}", .{reply.status});
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

// specrail: verifies specs/cli/judge.spec.md § 8.2 Typesafe
test "one request asks System One all of a subject's questions, with the key as a bearer token" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const r = try request(arena, .{
        .provider = .typesafe,
        .model = "jev-1.14.0",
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
    try testing.expectEqualStrings("authorization", r.headers[0].name);
    try testing.expectEqualStrings("Bearer secret", r.headers[0].value);
    try testing.expect(std.mem.find(u8, r.body, "secret") == null);
    const body = (try replies.parse(arena, r.body)).?;
    try testing.expectEqualStrings("jev-1.14.0", replies.string(replies.field(body, "model")).?);
    // The input is the object itself, whose keys the questions name.
    const state = replies.field(body, "state").?;
    const requirement = replies.string(replies.field(state, "requirement")).?;
    try testing.expectEqualStrings("It MUST say \"hi\".", requirement);
    const tests = replies.string(replies.field(state, "test")).?;
    try testing.expectEqualStrings("t.zig, from line 2:\n\ntest {}", tests);
    const questions = replies.field(body, "questions").?.object;
    try testing.expectEqual(@as(usize, 2), questions.count());
    for ([_][]const u8{ "q1", "q2" }) |name| {
        const q = questions.get(name).?;
        try testing.expectEqualStrings("choice", replies.field(q, "type").?.string);
        const criteria = replies.field(q, "criteria").?.object;
        try testing.expectEqual(@as(usize, 2), criteria.count());
        try testing.expectEqualStrings(wording.yes_means, criteria.get("yes").?.string);
        try testing.expectEqualStrings(wording.no_means, criteria.get("no").?.string);
    }
    const second = replies.field(questions.get("q2").?, "instructions").?.string;
    try testing.expect(std.mem.find(u8, second, "It [[MUST]] say \"hi\".") != null);
    try testing.expect(std.mem.find(u8, second, "verify that part on the platform ios?") != null);
    const clause = "That part, on its own:\n\nIt [[MUST]] say\n\n";
    try testing.expect(std.mem.find(u8, second, clause) != null);
}

test "System One's answers are read as the Decisions API's are, and its errors by their detail" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body =
        \\{"model":"jev-1.14.0","answers":{"q1":{"type":"choice","choice":"yes",
        \\ "confidence":0.9,"probabilities":{"yes":0.93,"no":0.07}}},
        \\ "usage":{"input_tokens":120,"output_tokens":12}}
    ;
    const got = try answers(arena, .{ .status = 200, .body = body }, 1);
    try testing.expectEqualSlices(u8, &.{93}, got.ok);
    const cases = [_]struct { u16, []const u8, []const u8 }{
        .{ 400, "{\"detail\":\"max_tokens_exceeded\"}", "status 400: max_tokens_exceeded" },
        .{
            422,
            "{\"detail\":[{\"loc\":[\"body\",\"model\"],\"msg\":\"Field required\"," ++
                "\"type\":\"missing\"}]}",
            "status 422: Field required",
        },
        .{ 401, "{\"detail\":{\"code\":\"invalid_api_key\"}}", "status 401: invalid_api_key" },
        .{ 529, "", "the API answered with status 529" },
    };
    for (cases) |case| {
        const status, const text, const want = case;
        const failed = try answers(arena, .{ .status = status, .body = text }, 1);
        try testing.expect(std.mem.endsWith(u8, failed.failed, want));
    }
}
