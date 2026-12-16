//! Asking a provider's model the judge's questions about one subject: the
//! request, sent over HTTPS, and the retries that a rate limit calls for.
//! What a provider's own API reads and writes is in a file of its own, as
//! `gemini.zig` is for `gemini`, which gives it as an `Api`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const gemini = @import("gemini.zig");
const Provider = @import("providers.zig").Provider;
const typesafe = @import("typesafe.zig");
const Wording = @import("wording.zig").Wording;

/// What judge needs of a provider's API, which the provider's own file
/// gives as `api`.
pub const Api = struct {
    /// The request that asks all the questions about one subject at once.
    request: *const fn (arena: Allocator, a: Asking) Allocator.Error!Request,
    /// The confidences a reply gives to yes for each of so many questions,
    /// or why it gives none.
    answers: *const fn (arena: Allocator, reply: Reply, count: usize) Allocator.Error!Answers,
    /// The seconds that a reply's body asks to wait before retrying, if it
    /// asks for any.
    retryDelay: *const fn (arena: Allocator, body: []const u8) Allocator.Error!?u64,
};

/// The API of `p`.
fn apiOf(p: Provider) Api {
    return switch (p) {
        .gemini => gemini.api,
        .typesafe => typesafe.api,
    };
}

/// A request to a provider's API: JSON, posted over HTTPS.
pub const Request = struct {
    url: []const u8,
    /// The headers that carry the API key. They go to the API's own host and
    /// nowhere else.
    headers: []const std.http.Header,
    body: []const u8,
    /// The copy of the API key that the request holds, as part of a header,
    /// which is wiped once the request is done; empty when the headers hold
    /// the key itself, and no copy of it.
    secret: []u8 = &.{},
};

/// What the API answered.
pub const Reply = struct {
    status: u16,
    /// The seconds that the `Retry-After` header asks to wait, when it gives
    /// a number of them.
    retry_after: ?u64 = null,
    body: []const u8,
};

/// What sending a request gave: a reply, or why there was none.
pub const Sent = union(enum) {
    /// Why no reply came, such as the name of a network error.
    failed: []const u8,
    reply: Reply,
};

/// Where requests go, and how judge waits before it retries one: the
/// network, or a stand-in in the tests.
pub const Transport = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    /// What a transport does: send a request, wait, and tell the time.
    pub const VTable = struct {
        post: *const fn (ptr: *anyopaque, arena: Allocator, r: Request) Allocator.Error!Sent,
        sleep: *const fn (ptr: *anyopaque, seconds: u64) Allocator.Error!void,
        /// Seconds on a clock that only goes forward.
        now: *const fn (ptr: *anyopaque) u64,
    };

    fn post(t: Transport, arena: Allocator, r: Request) Allocator.Error!Sent {
        return t.vtable.post(t.ptr, arena, r);
    }

    fn sleep(t: Transport, seconds: u64) Allocator.Error!void {
        return t.vtable.sleep(t.ptr, seconds);
    }

    fn now(t: Transport) u64 {
        return t.vtable.now(t.ptr);
    }
};

/// When the requests of one run may be sent, shared by all of them, as
/// they go out at once: once the API turns one away for a while, none goes
/// out until the wait is over, rather than each waiting on its own and all
/// of them coming back at once.
pub const Pace = struct {
    /// The transport's time before which no request goes out.
    resume_at: std.atomic.Value(u64) = .init(0),
    /// Told each time a refusal holds the run back longer than it was.
    notice: ?Notice = null,

    /// Whom to tell of a wait, and how.
    pub const Notice = struct {
        context: *anyopaque,
        say: *const fn (context: *anyopaque, status: u16, seconds: u64) void,
    };

    /// Waits until requests may go out.
    fn hold(p: *Pace, t: Transport) Allocator.Error!void {
        const at = p.resume_at.load(.acquire);
        const now = t.now();
        if (at > now) try t.sleep(at - now);
    }

    /// Holds every request back for `seconds` from now, as a reply with
    /// `status` asks, or longer when it is held back longer already.
    pub fn pause(p: *Pace, t: Transport, seconds: u64, status: u16) void {
        const until = t.now() + seconds;
        const before = p.resume_at.fetchMax(until, .acq_rel);
        if (until > before) if (p.notice) |n| n.say(n.context, status, seconds);
    }
};

/// The question about one requirement, which each provider words for its
/// own API.
pub const Question = struct {
    /// The requirement's keyword, such as `MUST`.
    word: []const u8,
    /// The requirement's sentence, with its keyword marked, as `[[MUST]]`.
    sentence: []const u8,
    /// The part of the sentence that the keyword governs, marked alike.
    clause: []const u8,
    /// For a cell, its platform; null for a leaf without a scope.
    platform: ?[]const u8 = null,
};

/// The questions about one subject, what the judge is shown of it, and the
/// model to ask.
pub const Asking = struct {
    provider: Provider,
    model: []const u8,
    /// The API key, which goes into the request's headers and nowhere else.
    key: []const u8,
    /// The specification, from the top of the leaf's files down to the leaf.
    requirement: []const u8,
    /// The tests, each under its path and first line.
    tests: []const u8,
    /// One question for each requirement, in order.
    questions: []const Question,
    /// How the questions are worded.
    wording: Wording,
};

/// The model's answers about one subject, or why there are none.
pub const Answers = union(enum) {
    /// Why the model gave no answers, ready to print.
    failed: []const u8,
    /// The confidence in each requirement, in percent, in the order of the
    /// questions.
    ok: []const u8,
};

/// The most times judge retries one request that the API turns away for a
/// while.
pub const retries_max = 5;

/// Whether a reply with `status` turns the request away for a while: 429
/// for a rate limit, and 503 and 529 from a server that is unavailable or
/// overloaded for now. Each provider uses some of them, and none uses them
/// for anything else.
fn turnedAway(status: u16) bool {
    return status == 429 or status == 503 or status == 529;
}

/// The seconds judge waits before its first retry when the response asks
/// for no wait of its own; each later retry waits twice as long.
pub const first_wait = 4;

/// The longest wait, in seconds, that judge does what a response asks for.
/// It gives up on a request that asks for longer, as one does once a daily
/// limit is spent, rather than seem to hang.
pub const wait_max = 10 * 60;

/// Asks the questions of `a` through `t`, and retries while the API turns
/// the request away for a while: for its rate limit, or because it is
/// unavailable. `pace` is shared by every request of the run.
pub fn ask(arena: Allocator, t: Transport, a: Asking, pace: *Pace) Allocator.Error!Answers {
    const api = apiOf(a.provider);
    const request = try api.request(arena, a);
    // No memory given back still holds the key.
    defer std.crypto.secureZero(u8, request.secret);
    var wait: u64 = first_wait;
    var last: u16 = 0;
    for (0..retries_max + 1) |retries| {
        try pace.hold(t);
        const reply = switch (try t.post(arena, request)) {
            .failed => |why| return .{ .failed = why },
            .reply => |r| r,
        };
        if (!turnedAway(reply.status)) return api.answers(arena, reply, a.questions.len);
        last = reply.status;
        if (retries == retries_max) break;
        const asked = reply.retry_after orelse try api.retryDelay(arena, reply.body);
        if (asked) |seconds| if (seconds > wait_max) {
            const msg = "the API asks to wait {d} seconds before trying again, with status {d}";
            return .{ .failed = try arena.print(msg, .{ seconds, reply.status }) };
        };
        pace.pause(t, asked orelse wait, reply.status);
        wait *= 2;
    }
    const msg = "the API turned the request away {d} times, the last with status {d}";
    return .{ .failed = try arena.print(msg, .{ retries_max + 1, last }) };
}

/// The network, over HTTPS that trusts the certificates the operating
/// system trusts.
pub const Network = struct {
    client: std.http.Client,

    /// A client that allocates with `gpa`, which must be thread-safe. The
    /// requests it sends hold the API key, so `gpa` wipes what it frees.
    pub fn init(gpa: Allocator, io: Io) Network {
        return .{ .client = .{ .allocator = gpa, .io = io } };
    }

    /// Closes the client's connections and frees what it holds.
    pub fn deinit(n: *Network) void {
        n.client.deinit();
    }

    /// The network, as a transport.
    pub fn transport(n: *Network) Transport {
        return .{ .ptr = n, .vtable = &.{ .post = post, .sleep = sleep, .now = now } };
    }

    fn now(ptr: *anyopaque) u64 {
        const n: *Network = @ptrCast(@alignCast(ptr));
        const ns = Io.Timestamp.now(n.client.io, .awake).nanoseconds;
        return @intCast(@divFloor(ns, std.time.ns_per_s));
    }

    fn post(ptr: *anyopaque, arena: Allocator, r: Request) Allocator.Error!Sent {
        const n: *Network = @ptrCast(@alignCast(ptr));
        // A connection kept open from an earlier request, which the server
        // has since closed, ends before any reply: the request goes again,
        // once, on a new connection.
        const first: ?Sent = n.send(arena, r) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.HttpConnectionClosing => null,
            // The client checks the server's certificate before it sends
            // anything, the key among it, and fails here when it cannot.
            else => return .{ .failed = @errorName(err) },
        };
        if (first) |sent| return sent;
        return n.send(arena, r) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => .{ .failed = @errorName(err) },
        };
    }

    fn send(n: *Network, arena: Allocator, r: Request) !Sent {
        var req = try n.client.request(.POST, try std.Uri.parse(r.url), .{
            // No redirect is followed, so the key reaches the API's own host
            // and no other.
            .redirect_behavior = .unhandled,
            .headers = .{
                // The key goes in the provider's own header, as one of
                // `r.headers`.
                .authorization = .omit,
                .content_type = .{ .override = "application/json" },
                // An answer is small, so it may as well come as it is.
                .accept_encoding = .{ .override = "identity" },
            },
            // Not `privileged_headers`, which the client writes into no
            // request at all.
            .extra_headers = r.headers,
        });
        defer req.deinit();
        req.transfer_encoding = .{ .content_length = r.body.len };
        var body = try req.sendBodyUnflushed(&.{});
        try body.writer.writeAll(r.body);
        try body.end();
        try req.connection.?.flush();
        var response = try req.receiveHead(&.{});
        const status = response.head.status;
        var retry_after: ?u64 = null;
        var it = response.head.iterateHeaders();
        while (it.next()) |h| {
            if (!std.ascii.eqlIgnoreCase(h.name, "retry-after")) continue;
            retry_after = std.fmt.parseInt(u64, std.mem.trim(u8, h.value, " \t"), 10) catch null;
        }
        if (response.head.content_encoding != .identity) return error.UnsupportedCompressionMethod;
        var transfer: [64]u8 = undefined;
        const reader = response.reader(&transfer);
        var out: Io.Writer.Allocating = .init(arena);
        _ = reader.streamRemaining(&out.writer) catch |err| switch (err) {
            error.ReadFailed => return response.bodyErr().?,
            else => |e| return e,
        };
        const reply: Reply = .{
            .status = @backingInt(status),
            .retry_after = retry_after,
            .body = out.written(),
        };
        return .{ .reply = reply };
    }

    fn sleep(ptr: *anyopaque, seconds: u64) Allocator.Error!void {
        const n: *Network = @ptrCast(@alignCast(ptr));
        n.client.io.sleep(.fromSeconds(@intCast(seconds)), .awake) catch |err| switch (err) {
            // A wait cut short only retries sooner.
            error.Canceled => return,
        };
    }
};

/// A stand-in for a provider's API, for tests: it gives the next of its
/// replies to each request, and keeps the requests and the waits.
pub const Script = struct {
    /// Where the requests and waits are kept.
    arena: Allocator,
    replies: []const Sent,
    requests: std.ArrayList(Request) = .empty,
    waits: std.ArrayList(u64) = .empty,
    /// Its time, which goes forward only as it waits.
    clock: u64 = 0,
    /// Guards the rest, as requests can come from several threads at once.
    mutex: Io.Mutex = .init,

    /// The script, as a transport.
    pub fn transport(s: *Script) Transport {
        return .{ .ptr = s, .vtable = &.{ .post = post, .sleep = sleep, .now = now } };
    }

    fn post(ptr: *anyopaque, _: Allocator, r: Request) Allocator.Error!Sent {
        const s: *Script = @ptrCast(@alignCast(ptr));
        s.mutex.lockUncancelable(std.testing.io);
        defer s.mutex.unlock(std.testing.io);
        // The request is in memory its sender reuses, so the script keeps a
        // copy.
        const headers = try s.arena.dupe(std.http.Header, r.headers);
        for (headers) |*h| h.* = .{
            .name = try s.arena.dupe(u8, h.name),
            .value = try s.arena.dupe(u8, h.value),
        };
        const kept: Request = .{
            .url = try s.arena.dupe(u8, r.url),
            .headers = headers,
            .body = try s.arena.dupe(u8, r.body),
        };
        const i = s.requests.items.len;
        try s.requests.append(s.arena, kept);
        if (i >= s.replies.len) return .{ .failed = "the script has no more replies" };
        return s.replies[i];
    }

    fn sleep(ptr: *anyopaque, seconds: u64) Allocator.Error!void {
        const s: *Script = @ptrCast(@alignCast(ptr));
        s.mutex.lockUncancelable(std.testing.io);
        defer s.mutex.unlock(std.testing.io);
        try s.waits.append(s.arena, seconds);
        s.clock += seconds;
    }

    fn now(ptr: *anyopaque) u64 {
        const s: *Script = @ptrCast(@alignCast(ptr));
        s.mutex.lockUncancelable(std.testing.io);
        defer s.mutex.unlock(std.testing.io);
        return s.clock;
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;
const Wiping = @import("wiping.zig").Wiping;

/// The questions the tests ask, of the model the tests use.
const asking: Asking = .{
    .provider = .gemini,
    .model = "gemini-decision-1",
    .key = "k",
    .requirement = "# § 1 One\n\nIt MUST work.",
    .tests = "src/a_test.zig, from line 2:\n\ntest {}",
    .questions = &.{.{
        .word = "MUST",
        .sentence = "It [[MUST]] work.",
        .clause = "It [[MUST]] work.",
    }},
    .wording = gemini.wording,
};

const answered: Sent = .{ .reply = .{
    .status = 200,
    .body = "{\"answers\":{\"q1\":{\"type\":\"choice\",\"choice\":\"yes\"," ++
        "\"probabilities\":{\"yes\":0.9,\"no\":0.1},\"confidence\":0.9}}}",
} };

// specrail: verifies specs/cli/judge.spec.md § 5.6 Retries
test "a request turned away for a while is retried, after the wait asked for or a doubling one" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const limited = "{\"error\":{\"code\":429,\"status\":\"RESOURCE_EXHAUSTED\"}}";
    const delayed = "{\"error\":{\"code\":429,\"details\":[{\"@type\":" ++
        "\"type.googleapis.com/google.rpc.RetryInfo\",\"retryDelay\":\"12.5s\"}]}}";
    const overloaded = "{\"error\":{\"code\":503,\"status\":\"UNAVAILABLE\"}}";
    var script: Script = .{ .arena = arena, .replies = &.{
        .{ .reply = .{ .status = 429, .retry_after = 30, .body = limited } },
        .{ .reply = .{ .status = 429, .body = delayed } },
        .{ .reply = .{ .status = 503, .body = overloaded } },
        .{ .reply = .{ .status = 529, .body = "" } },
        answered,
    } };
    var pace: Pace = .{};
    const got = try ask(arena, script.transport(), asking, &pace);
    try testing.expectEqualSlices(u8, &.{90}, got.ok);
    // The header's wait, then the body's, rounded up, then the doubling ones.
    try testing.expectEqualSlices(u64, &.{ 30, 13, 16, 32 }, script.waits.items);

    const turned_away: Sent = .{ .reply = .{ .status = 429, .body = limited } };
    var spent: Script = .{ .arena = arena, .replies = &@as([7]Sent, @splat(turned_away)) };
    pace = .{};
    const gave_up = try ask(arena, spent.transport(), asking, &pace);
    try testing.expectEqualStrings(
        "the API turned the request away 6 times, the last with status 429",
        gave_up.failed,
    );
    try testing.expectEqual(@as(usize, 6), spent.requests.items.len);
    try testing.expectEqualSlices(u64, &.{ 4, 8, 16, 32, 64 }, spent.waits.items);

    // A wait as long as a day's limit asks for is not worth waiting for.
    var daily: Script = .{ .arena = arena, .replies = &.{
        .{ .reply = .{ .status = 429, .retry_after = 3600, .body = limited } },
    } };
    pace = .{};
    const refused = try ask(arena, daily.transport(), asking, &pace);
    try testing.expectEqualStrings(
        "the API asks to wait 3600 seconds before trying again, with status 429",
        refused.failed,
    );
    // Other errors are not retried.
    var broken: Script = .{ .arena = arena, .replies = &.{
        .{ .reply = .{ .status = 500, .body = "" } },
        answered,
    } };
    pace = .{};
    const failed = try ask(arena, broken.transport(), asking, &pace);
    try testing.expectEqualStrings("the API answered with status 500", failed.failed);
    try testing.expectEqual(@as(usize, 1), broken.requests.items.len);
    try testing.expectEqual(@as(usize, 0), daily.waits.items.len);
}

test "a request that gets no reply fails with the reason, and is not retried" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var script: Script = .{ .arena = arena, .replies = &.{
        .{ .failed = "TlsCertificateNotVerified" },
        answered,
    } };
    var pace: Pace = .{};
    const got = try ask(arena, script.transport(), asking, &pace);
    try testing.expectEqualStrings("TlsCertificateNotVerified", got.failed);
    try testing.expectEqual(@as(usize, 1), script.requests.items.len);
}

/// A stand-in for an API that answers yes, and keeps where the first
/// header of the last request it got was, and what it said then.
const Peek = struct {
    header: []const u8 = "",
    said: [64]u8 = undefined,
    said_len: usize = 0,

    fn transport(p: *Peek) Transport {
        return .{ .ptr = p, .vtable = &.{ .post = post, .sleep = sleep, .now = now } };
    }

    fn post(ptr: *anyopaque, _: Allocator, r: Request) Allocator.Error!Sent {
        const p: *Peek = @ptrCast(@alignCast(ptr));
        p.header = r.headers[0].value;
        p.said_len = @min(p.said.len, p.header.len);
        @memcpy(p.said[0..p.said_len], p.header[0..p.said_len]);
        return answered;
    }

    fn sleep(_: *anyopaque, _: u64) Allocator.Error!void {
        // Nothing here asks to wait.
    }

    fn now(_: *anyopaque) u64 {
        return 0;
    }
};

// specrail: verifies specs/cli/judge.spec.md § 1.8.1 Copies of the key
test "the copy of the key a request makes is wiped once the request is done" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var peek: Peek = .{};
    var pace: Pace = .{};
    var jev = asking;
    jev.provider = .typesafe;
    jev.model = "jev-1.14.0";
    jev.key = "the-key";
    const got = try ask(arena, peek.transport(), jev, &pace);
    try testing.expectEqualSlices(u8, &.{90}, got.ok);
    // The request held "Bearer the-key" while it was in flight.
    try testing.expectEqualStrings("Bearer the-key", peek.said[0..peek.said_len]);
    for (peek.header) |c| try testing.expectEqual(@as(u8, 0), c);
    // The key itself, which is not a copy, is left alone.
    try testing.expectEqualStrings("the-key", jev.key);
}

// specrail: verifies specs/cli/judge.spec.md § 5.6 Retries
test "a request waits out the wait that another request of the run was asked for" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var script: Script = .{ .arena = arena, .replies = &.{answered} };
    const t = script.transport();
    // Another request of the run was turned away, and asked to wait 30
    // seconds: this one goes out only once they have passed.
    var pace: Pace = .{};
    pace.pause(t, 30, 429);
    const got = try ask(arena, t, asking, &pace);
    try testing.expectEqualSlices(u8, &.{90}, got.ok);
    try testing.expectEqualSlices(u64, &.{30}, script.waits.items);
    // A shorter wait asked for later does not cut a longer one short.
    pace.pause(t, 50, 429);
    pace.pause(t, 10, 429);
    try testing.expectEqual(@as(u64, 30 + 50), pace.resume_at.load(.acquire));
}

/// What the local server saw of the one request it took.
const Seen = struct {
    head: []const u8,
    body: []const u8,
};

const ServeError = Io.net.Server.AcceptError || Io.Reader.DelimiterError ||
    std.fmt.ParseIntError || Allocator.Error || Io.Writer.Error;

/// Takes one connection on `server`, reads one request from it, and answers
/// it with `reply`, a whole HTTP response.
fn serveOnce(
    io: Io,
    server: *Io.net.Server,
    arena: Allocator,
    reply: []const u8,
) ServeError!Seen {
    const stream = try server.accept(io);
    defer stream.close(io);
    var in_buf: [4096]u8 = undefined;
    var in = stream.reader(io, &in_buf);
    var head: std.ArrayList(u8) = .empty;
    errdefer head.deinit(arena);
    var length: usize = 0;
    const length_name = "content-length:";
    for (0..64) |_| {
        const line = try in.interface.takeDelimiterInclusive('\n');
        try head.appendSlice(arena, line);
        if (std.mem.eql(u8, line, "\r\n")) break;
        if (std.ascii.startsWithIgnoreCase(line, length_name)) {
            const digits = std.mem.trim(u8, line[length_name.len..], " \r\n");
            length = try std.fmt.parseInt(usize, digits, 10);
        }
    }
    const body = try arena.dupe(u8, try in.interface.take(length));
    var out_buf: [256]u8 = undefined;
    var out = stream.writer(io, &out_buf);
    try out.interface.writeAll(reply);
    try out.interface.flush();
    return .{ .head = head.items, .body = body };
}

test "the network posts the request with the key in its header, and reads the reply" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const reply = "HTTP/1.1 429 Too Many Requests\r\nretry-after: 7\r\n" ++
        "content-length: 2\r\nconnection: close\r\n\r\n{}";
    var serving = try io.concurrent(serveOnce, .{ io, &server, arena, reply });
    var network: Network = .init(testing.allocator, io);
    defer network.deinit();
    const port = server.socket.address.getPort();
    const sent = try network.transport().post(arena, .{
        .url = try arena.print("http://127.0.0.1:{d}/v1beta/decisions", .{port}),
        .headers = &.{.{ .name = "x-goog-api-key", .value = "the-key" }},
        .body = "{\"model\":\"m\"}",
    });
    if (sent == .failed) {
        std.debug.print("the request failed: {s}\n", .{sent.failed});
        // The server would wait for ever for the connection that never came.
        _ = serving.cancel(io) catch |err| std.debug.print("{s}\n", .{@errorName(err)});
        return error.TestUnexpectedResult;
    }
    const seen = try serving.await(io);
    try testing.expect(std.mem.startsWith(u8, seen.head, "POST /v1beta/decisions HTTP/1.1\r\n"));
    for ([_][]const u8{
        "x-goog-api-key: the-key\r\n",
        "content-type: application/json\r\n",
        "accept-encoding: identity\r\n",
    }) |header| {
        if (std.mem.find(u8, seen.head, header) != null) continue;
        std.debug.print("no '{s}' in:\n{s}\n", .{ header, seen.head });
        return error.TestUnexpectedResult;
    }
    try testing.expectEqualStrings("{\"model\":\"m\"}", seen.body);
    try testing.expectEqual(@as(u16, 429), sent.reply.status);
    try testing.expectEqual(@as(?u64, 7), sent.reply.retry_after);
    try testing.expectEqualStrings("{}", sent.reply.body);
}

/// Takes two connections on `server`: hangs up on the first once it has
/// read its request, without a reply, and answers the second with `reply`.
fn hangUpOnce(io: Io, server: *Io.net.Server, arena: Allocator, reply: []const u8) ServeError!Seen {
    _ = try serveOnce(io, server, arena, "");
    return serveOnce(io, server, arena, reply);
}

// specrail: verifies specs/cli/judge.spec.md § 5.6 Retries
test "a request whose connection closes before any reply goes again, once, on a new one" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const reply = "HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\n{}";
    var serving = try io.concurrent(hangUpOnce, .{ io, &server, arena, reply });
    var network: Network = .init(testing.allocator, io);
    defer network.deinit();
    const port = server.socket.address.getPort();
    const sent = try network.transport().post(arena, .{
        .url = try arena.print("http://127.0.0.1:{d}/v1beta/decisions", .{port}),
        .headers = &.{.{ .name = "x-goog-api-key", .value = "the-key" }},
        .body = "{}",
    });
    if (sent == .failed) {
        std.debug.print("the request failed: {s}\n", .{sent.failed});
        _ = serving.cancel(io) catch |err| std.debug.print("{s}\n", .{@errorName(err)});
        return error.TestUnexpectedResult;
    }
    _ = try serving.await(io);
    try testing.expectEqual(@as(u16, 200), sent.reply.status);
}

/// Takes connections on `server`, counting them in `taken`: hangs up on the
/// first two once it has read their requests, and answers a third.
fn hangUpTwice(
    io: Io,
    server: *Io.net.Server,
    arena: Allocator,
    taken: *std.atomic.Value(usize),
) ServeError!void {
    const reply = "HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\n{}";
    for ([_][]const u8{ "", "", reply }) |said| {
        _ = try serveOnce(io, server, arena, said);
        _ = taken.fetchAdd(1, .acq_rel);
    }
}

// specrail: verifies specs/cli/judge.spec.md § 5.6 Retries
test "a request whose second connection closes before any reply too fails, and goes no third time" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var taken: std.atomic.Value(usize) = .init(0);
    var serving = try io.concurrent(hangUpTwice, .{ io, &server, arena, &taken });
    var network: Network = .init(testing.allocator, io);
    defer network.deinit();
    const sent = try network.transport().post(arena, .{
        .url = try arena.print("http://127.0.0.1:{d}/v1beta/decisions", .{
            server.socket.address.getPort(),
        }),
        .headers = &.{.{ .name = "x-goog-api-key", .value = "the-key" }},
        .body = "{}",
    });
    // A third request would have been answered. The server still waits for it.
    _ = serving.cancel(io) catch {};
    try testing.expect(sent == .failed);
    try testing.expectEqualStrings("HttpConnectionClosing", sent.failed);
    try testing.expectEqual(@as(usize, 2), taken.load(.acquire));
}

/// Memory from `child` that counts the bytes given back to it, and those of
/// them that were not zero.
const Watched = struct {
    child: Allocator,
    returned: std.atomic.Value(usize) = .init(0),
    unwiped: std.atomic.Value(usize) = .init(0),

    fn allocator(w: *Watched) Allocator {
        return .{ .ptr = w, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn look(w: *Watched, memory: []const u8) void {
        _ = w.returned.fetchAdd(memory.len, .acq_rel);
        _ = w.unwiped.fetchAdd(memory.len - std.mem.countScalar(u8, memory, 0), .acq_rel);
    }

    // Each takes its parameters as std.mem.Allocator.VTable has them.
    fn alloc(
        ptr: *anyopaque,
        len: usize,
        alignment: std.mem.Alignment,
        ret_addr: usize,
    ) ?[*]u8 { // order: as VTable
        const w: *Watched = @ptrCast(@alignCast(ptr));
        return w.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(
        ptr: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) bool { // order: as VTable
        const w: *Watched = @ptrCast(@alignCast(ptr));
        if (new_len < memory.len) w.look(memory[new_len..]);
        return w.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(
        _: *anyopaque,
        _: []u8,
        _: std.mem.Alignment,
        _: usize,
        _: usize,
    ) ?[*]u8 { // order: as VTable
        return null;
    }

    fn free(
        ptr: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        ret_addr: usize,
    ) void { // order: as VTable
        const w: *Watched = @ptrCast(@alignCast(ptr));
        w.look(memory);
        w.child.rawFree(memory, alignment, ret_addr);
    }
};

/// Posts a request with an API key to a server of its own, over a client
/// that allocates with `gpa`, and closes the client.
fn postOnce(gpa: Allocator) !void {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const reply = "HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\n{}";
    var serving = try io.concurrent(serveOnce, .{ io, &server, arena, reply });
    var network: Network = .init(gpa, io);
    defer network.deinit();
    const port = server.socket.address.getPort();
    const sent = try network.transport().post(arena, .{
        .url = try arena.print("http://127.0.0.1:{d}/v1beta/decisions", .{port}),
        .headers = &.{.{ .name = "x-goog-api-key", .value = "the-key" }},
        .body = "{}",
    });
    if (sent == .failed) {
        _ = serving.cancel(io) catch |err| std.debug.print("{s}\n", .{@errorName(err)});
        return error.TestUnexpectedResult;
    }
    _ = try serving.await(io);
}

// specrail: verifies specs/cli/judge.spec.md § 1.8.2 Memory of the requests
test "each byte that the HTTPS client used for a request is zero when it gives it back" {
    // The client allocates through Wiping, as judge has it do.
    var watched: Watched = .{ .child = testing.allocator };
    var wiping: Wiping = .{ .child = watched.allocator() };
    try postOnce(wiping.allocator());
    try testing.expect(watched.returned.load(.acquire) > 0);
    try testing.expectEqual(@as(usize, 0), watched.unwiped.load(.acquire));
    // Without Wiping, what it gives back is not zero.
    var bare: Watched = .{ .child = testing.allocator };
    try postOnce(bare.allocator());
    try testing.expect(bare.unwiped.load(.acquire) > 0);
}
